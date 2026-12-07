import 'dart:convert';

import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/services/remote_config/remote_config.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// TVBox 爬虫宿主诊断页。
///
/// 这一页不做业务，只做一件事：把「jar 能不能下 → 类能不能找 → 实例能不能建
/// → spider 方法能不能调」四个环节的状态和失败原因全部摊在屏幕上。
///
/// 为什么要专门做这一页：DexClassLoader 加载第三方 jar 属于纯运行时行为，
/// CI 只保证编得过，跑不跑得通必须真机验。而电视上没有 adb、没发复制文本，
/// 一旦失败只说「不行」就等于没法排查——所以每一步都要落成可读文案，
/// 让用户拍照就能定位问题。
///
/// 界面文案暂时硬编码中文：它是接入期工具，等功能收敛后随板块 UI
/// 一起走 i18n。
class VodDiagPage extends ConsumerStatefulWidget {
  const VodDiagPage({super.key});

  @override
  ConsumerState<VodDiagPage> createState() => _VodDiagPageState();
}

class _VodDiagPageState extends ConsumerState<VodDiagPage> {
  static const double _pagePadding = 32;
  static const String _siteKey = 'diag';

  String _jarUrl = '';
  String _ext = '';
  String? _selectedApi;

  /// 当前选中的云端站点。jar 可能按 siteKey 隔离 spider 实例与它写入的
  /// Cookie，所以探测配置中心必须用与真实播放完全一致的 key，不能沿用
  /// 手输模式那个固定的 'diag'。
  VodSite? _selectedSite;

  /// 配置中心探测的原始输出，单独成段：用户在电视上只能截图，
  /// jar 返回什么就原样摆出来，不做业务解读。
  String _probeOutput = '';

  /// 云端下发的 TVBox 源与站点。电视上用遥控器打长 URL 不现实，
  /// 所以主路径是「从云端选源」，手输只作为兜底。
  VodConfig _vod = VodConfig.empty;

  /// 云端源的一行摘要，单独显示，避免被诊断/操作输出覆盖。
  String _cloudHint = '正在读取云端配置…';

  VodHostDiagnostics? _diagnostics;
  VodJarInspection? _inspection;
  VodSitePreparation? _preparation;
  VodSpiderCall? _callResult;

  /// 上次崩溃的取证。扫码登录那类「点一下就退回桌面」的问题，系统日志在
  /// 电视上拿不到，只能靠原生侧常驻的这份记录。
  VodCrashReport? _crash;

  /// 当前 APK 版本：截图时必须带上，否则无法判断取证机制是否已包含在这次安装里。
  String _appVersion = '读取中';

  String _output = '';
  bool _busy = false;

  /// 本次忙碌期间由 [_step] 写入的最后一条进度文案。
  /// 用来区分「这次操作到底有没有自己的最终输出」：没有的话，
  /// [_guard] 收尾时要把输出区从进度文案改成「完成」，
  /// 否则界面会永远停在「遍历分类 8/8…」这样的中间态。
  String? _busyStep;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadCloudConfig();
      _runDiagnostics();
      _loadCrashReport();
      PackageInfo.fromPlatform().then((info) {
        if (mounted) setState(() => _appVersion = '${info.version}+${info.buildNumber}');
      }).catchError((_) {
        if (mounted) setState(() => _appVersion = '未知');
      });
    });
  }

  /// 读崩溃取证（不弹任何提示：没有崩溃就是空段）。
  Future<void> _loadCrashReport() async {
    if (!VodSpiderChannel.isSupported) return;
    final report = await VodSpiderChannel.crashLog();
    if (!mounted) return;
    setState(() => _crash = report);
  }

  // --------------------------------------------------------------- 操作

  /// 读云端已展开的源与站点。这条路走通之后，真机验证就只剩点选，
  /// 不用在电视上敲地址。
  void _loadCloudConfig() {
    final vod = RemoteConfigService.vod;
    if (!mounted) return;
    setState(() {
      _vod = vod;
      if (vod.isEmpty) {
        _cloudHint = '云端没有下发 TVBox 源。\n'
            '先在编辑器「TVBox 源」导入一个配置，到「终端管理」给这台设备勾选源，'
            '再回到这里点「重新检测」。';
        return;
      }
      final withJar = vod.sources.where((source) => source.hasJar).length;
      _cloudHint = '${vod.sources.length} 个源（$withJar 个带 spider jar）、'
          '${vod.sites.length} 个站点。';
      // 只有一个带 jar 的源时直接预填，少按两次遥控器。
      if (withJar == 1) {
        _jarUrl = vod.sources.firstWhere((source) => source.hasJar).jar;
      }
    });
  }

  Future<void> _pickCloudSource() async {
    final candidates = _vod.sources.where((source) => source.hasJar).toList();
    if (candidates.isEmpty) {
      setState(() => _output = _vod.sources.isEmpty
          ? '云端没有下发源。'
          : '云端 ${_vod.sources.length} 个源都没有配置 spider jar 地址。\n'
              '到编辑器「TVBox 源」里补上 jar（就是 TVBox 配置里的 spider 字段）。');
      return;
    }
    final picked = await TvDialogUtils.showSelect<VodSource>(
      context: context,
      title: '选择源',
      items: candidates
          .map((source) => TvSelectItem<VodSource>(title: source.name, value: source, subtitle: source.jar))
          .toList(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _jarUrl = picked.jar;
      _inspection = null;
      _preparation = null;
      _callResult = null;
      _selectedApi = null;
      _selectedSite = null;
      _output = '已选源「${picked.name}」，jar: ${picked.jar}';
    });
  }

  /// 从云端站点列表直接选一个，同时带上它的 api 与 ext。
  Future<void> _pickCloudSite() async {
    final candidates = _vod.spiderSites;
    if (candidates.isEmpty) {
      setState(() => _output = _vod.sites.isEmpty
          ? '云端没有下发站点。'
          : '云端 ${_vod.sites.length} 个站点里没有 csp_ 站点（都是纯 HTTP 采集站），'
              '不需要 spider jar。');
      return;
    }
    final picked = await TvDialogUtils.showSelect<VodSite>(
      context: context,
      title: '选择站点',
      items: candidates
          .map((site) => TvSelectItem<VodSite>(
                title: site.name,
                value: site,
                subtitle: '${site.spiderKey}${site.ext.isEmpty ? '' : ' · ext 已配置'}',
              ))
          .toList(),
    );
    if (picked == null || !mounted) return;
    final jar = _vod.jarFor(picked);
    setState(() {
      _selectedApi = picked.spiderKey;
      _ext = picked.ext;
      if (jar != null) _jarUrl = jar;
      _selectedSite = picked;
      _inspection = null;
      _preparation = null;
      _callResult = null;
      _output = '已选站点「${picked.name}」（${picked.api}）'
          '${jar == null ? '\n注意：该站点所属源没有 jar，加载会失败。' : ''}';
    });
  }

  Future<void> _runDiagnostics() async {
    await _guard(() async {
      final diag = await VodSpiderChannel.diagnostics();
      if (!mounted) return;
      setState(() {
        _diagnostics = diag;
        if (diag.ok) {
          _output = '宿主环境正常：契约类与运行时实现类都已就位。'
              '填入 spider jar 地址后点「检查 jar」。';
        } else {
          final parts = <String>[];
          if (diag.hostClassesMissing.isNotEmpty) {
            final guava = diag.hostClassesMissing
                .where((name) => name.startsWith('com.google.common.'))
                .toList();
            parts.add('契约类缺失：${diag.hostClassesMissing.join(', ')}\n'
                'catvod-api.jar 没打进 APK，或被打包器裁掉了。'
                '${guava.isEmpty ? '' : '\n其中 ${guava.join('、')} 是 jar 内 Task 工具的执行依赖，'
                    '缺了会让所有走异步任务的站点（大多数网盘都属于这类）在播放阶段报 '
                    'NoClassDefFoundError。'}');
          }
          if (diag.runtimeClassesMissing.isNotEmpty) {
            parts.add('运行时实现类缺失：${diag.runtimeClassesMissing.join(', ')}\n'
                '这些类由 src/main/java/com/github/catvod 提供，'
                '缺了说明依赖没声明或 R8 规则漏写。');
          }
          _output = parts.join('\n\n');
        }
        if (diag.optionalClassesMissing.isNotEmpty) {
          _output += '\n\n可选能力未启用（只影响特定站点，不阻断基础链路）：\n'
              '${diag.optionalClassesMissing.join(', ')}';
        }
        // QuickJS 单独一行：它决定 `new Js()` 那类 jar 站点能不能跑，
        // 而「类在不在」看不出来，只能看真求值结果。
        _output += diag.quickJs.available
            ? '\n\nQuickJS：可用（已求值 6 × 7 = 42）。'
            : '\n\nQuickJS：不可用 —— ${diag.quickJs.error ?? '当前 ABI 未打包运行时'}。'
                '用到 Js 的站点会失败，其余站点不受影响。';
      });
    });
  }

  Future<void> _editJarUrl() async {
    final value = await TvDialogUtils.showInput(
      context: context,
      title: 'spider jar 地址',
      hintText: 'https://…/spider.jar',
      initialValue: _jarUrl,
    );
    if (value == null || !mounted) return;
    setState(() {
      _jarUrl = value.trim();
      _inspection = null;
      _preparation = null;
      _callResult = null;
      _selectedApi = null;
      _selectedSite = null;
    });
  }

  Future<void> _editExt() async {
    final value = await TvDialogUtils.showInput(
      context: context,
      title: '站点 ext 参数（可留空）',
      hintText: '多数站点留空，个别需要 token 或地址',
      initialValue: _ext,
    );
    if (value == null || !mounted) return;
    setState(() => _ext = value.trim());
  }

  Future<void> _inspectJar() async {
    if (_jarUrl.isEmpty) {
      setState(() => _output = '先填写 spider jar 地址。');
      return;
    }
    await _guard(() async {
      final result = await VodSpiderChannel.inspectJar(url: _jarUrl, force: true);
      if (!mounted) return;
      setState(() {
        _inspection = result;
        _preparation = null;
        _callResult = null;
        if (!result.ok) {
          _selectedApi = null;
          _output = 'jar 检查失败：\n${result.failure!.summary}';
          return;
        }
        _selectedApi = result.spiders.isNotEmpty ? result.spiders.first : null;
        _output = result.spiders.isEmpty
            ? 'jar 下载成功，但里面没有 com.github.catvod.spider.* 类。\n'
                '可能这个 jar 只是运行时依赖包，不是爬虫 jar。'
            : 'jar 里有 ${result.spiders.length} 个爬虫类，先选中一个再点「加载站点」。';
      });
    });
  }

  Future<void> _prepareAndCall() async {
    final api = _selectedApi;
    if (api == null) {
      setState(() => _output = '还没有选中爬虫类，先检查 jar。');
      return;
    }
    await _guard(() async {
      final prepared = await VodSpiderChannel.prepareSite(
        siteKey: _siteKey,
        jarUrl: _jarUrl,
        api: 'csp_$api',
        ext: _ext,
        force: true,
      );
      if (!mounted) return;
      if (!prepared.ok) {
        setState(() {
          _preparation = prepared;
          _callResult = null;
          _output = '实例化失败：\n${prepared.failure!.summary}';
        });
        return;
      }

      final call = await VodSpiderChannel.homeContent(siteKey: _siteKey);
      if (!mounted) return;
      setState(() {
        _preparation = prepared;
        _callResult = call;
        _output = call.ok
            ? 'homeContent 成功（${call.elapsedMs} ms）\n\n${_preview(call.value)}'
            : 'homeContent 失败：\n${call.failure!.summary}'
                '${call.failure!.stack == null ? '' : '\n\n${call.failure!.stack}'}';
      });
    });
  }

  /// 配置中心探测：用真实站点的 key/ext 建实例，把 spider 能吐出来的
  /// 入口全部调一遍并原样攒起来。
  ///
  /// 为什么四个入口都调：加固 jar 的登录/Cookie 入口没有公开协议，
  /// 可能藏在 home 的 class 里、某个分类的 tid 里，也可能只认 action。
  /// 与其猜一个字段名改一版发一次，不如真机一次把原始返回拍回来。
  Future<void> _probeConfigCenter() async {
    final site = _selectedSite;
    if (site == null) {
      setState(() => _probeOutput = '先用「从云端选站点」选中「配置中心」站点。');
      return;
    }
    final key = site.key.isEmpty ? site.id : site.key;
    final jar = _vod.jarFor(site);
    if (jar == null) {
      setState(() => _probeOutput = '该站点所属源没有 jar，无法加载配置中心 spider。');
      return;
    }
    await _guard(() async {
      final lines = <String>[
        '站点：${site.name}（${site.api}）',
        'siteKey：$key',
        'ext：${site.ext.isEmpty ? '(空)' : site.ext}',
      ];
      final prepared = await VodSpiderChannel.prepareSite(
        siteKey: key,
        jarUrl: jar,
        api: site.api,
        ext: site.ext,
        jarMd5: _vod.spiderMd5For(site) ?? '',
        force: true,
      );
      if (!mounted) return;
      if (!prepared.ok) {
        setState(() {
          _probeOutput = '${lines.join('\n')}\n\n实例化失败：\n${prepared.failure!.summary}';
        });
        return;
      }
      lines.add('实例化：成功（${prepared.initModes.join(' + ')}）');

      // 依次探测：home 通常列网盘入口，分类和详情可能带登录地址，
      // action 是部分 jar 的 Cookie 写入口。任一失败都要记下来，
      // 「不支持」本身也是判断协议的关键信息。
      _step('探测 1/4：homeContent(filter=true)…');
      await _probeStep(lines, 'homeContent(filter=true)',
          () => VodSpiderChannel.homeContent(siteKey: key, filter: true));
      if (!mounted) return;
      _step('探测 2/4：categoryContent(tid=1)…');
      await _probeStep(lines, 'categoryContent(tid=1)',
          () => VodSpiderChannel.categoryContent(siteKey: key, tid: '1'));
      if (!mounted) return;
      _step('探测 3/4：action(login)…');
      await _probeStep(lines, 'action(login)',
          () => VodSpiderChannel.action(siteKey: key, action: 'login'));
      if (!mounted) return;
      _step('探测 4/4：action(cookie)…');
      await _probeStep(lines, 'action(cookie)',
          () => VodSpiderChannel.action(siteKey: key, action: 'cookie'));
      if (!mounted) return;
      setState(() => _probeOutput = lines.join('\n\n'));
    });
  }

  /// 遍历 home 返回的全部分类，逐类调 categoryContent 并对首条取 detail。
  ///
  /// 为什么需要这一步：配置中心的登录入口不在 home、也不认 action('login')，
  /// 它就是普通分类（quark/uc/baidu…）。一次把每个分类的条目和首条详情
  /// 摊开，才能看出「扫码登录」这一步到底长什么样、要不要单独调接口。
  Future<void> _probeCategories() async {
    final site = _selectedSite;
    if (site == null) {
      setState(() => _probeOutput = '先用「从云端选站点」选中「配置中心」站点。');
      return;
    }
    final key = site.key.isEmpty ? site.id : site.key;
    final jar = _vod.jarFor(site);
    if (jar == null) {
      setState(() => _probeOutput = '该站点所属源没有 jar，无法加载配置中心 spider。');
      return;
    }
    await _guard(() async {
      final lines = <String>['站点：${site.name}（${site.api}）', 'siteKey：$key'];
      final prepared = await VodSpiderChannel.prepareSite(
        siteKey: key,
        jarUrl: jar,
        api: site.api,
        ext: site.ext,
        jarMd5: _vod.spiderMd5For(site) ?? '',
        force: true,
      );
      if (!mounted) return;
      if (!prepared.ok) {
        setState(() {
          _probeOutput = '${lines.join('\n')}\n\n实例化失败：\n${prepared.failure!.summary}';
        });
        return;
      }
      final home = await VodSpiderChannel.homeContent(siteKey: key, filter: false);
      if (!mounted) return;
      final classes = <(String, String)>[];
      final rawClass = home.jsonObject?['class'];
      if (rawClass is List) {
        for (final item in rawClass.whereType<Map>()) {
          final id = item['type_id']?.toString() ?? '';
          if (id.isEmpty) continue;
          classes.add((id, item['type_name']?.toString() ?? id));
        }
      }
      lines.add('home 分类 ${classes.length} 个：'
          '${classes.map((c) => '${c.$2}(${c.$1})').join('、')}');
      // 分类为空时下面循环不执行，这里先落一次，避免界面一直停在「执行中」。
      if (mounted) setState(() => _probeOutput = lines.join('\n\n'));
      // 只取前 8 个：网盘类都排在前面，全跑会在电视上等太久。
      final targets = classes.take(8).toList();
      for (var i = 0; i < targets.length; i++) {
        final (tid, name) = targets[i];
        _step('遍历分类 ${i + 1}/${targets.length}：$name…');
        final result = await VodSpiderChannel.categoryContent(
          siteKey: key,
          tid: tid,
          filter: false,
        );
        final items = result.jsonList();
        final brief = items
            .take(4)
            .map((item) => '${item['vod_name'] ?? '?'}[${item['vod_id'] ?? '?'}]')
            .join('、');
        lines.add('分类 $name($tid) → ${items.length} 条：$brief');
        final firstId = items.isEmpty ? '' : (items.first['vod_id']?.toString() ?? '');
        if (firstId.isNotEmpty) {
          final detail = await VodSpiderChannel.detailContent(
            siteKey: key,
            ids: <String>[firstId],
          );
          lines.add('  └ 详情 $firstId：${_foldImages((detail.value ?? '').trim(), 700)}');
        }
        if (!mounted) return;
        setState(() => _probeOutput = lines.join('\n\n'));
      }
    });
  }

  /// 宿主存储扫描：spider 的 Cookie 最终写在哪。
  ///
  /// 加固壳里读不到键名，但 prefs 是明文的——扫描一遍就能看出有没有
  /// 已登录的 Cookie、存在哪个键，据此决定云端注入写哪。
  Future<void> _probeStorage() async {
    await _guard(() async {
      _step('扫描 shared_prefs 与 files 目录…');
      final scan = await VodSpiderChannel.storageScan();
      if (!mounted) return;
      if (!scan.ok) {
        setState(() => _probeOutput = '存储扫描失败：${scan.failure!.summary}');
        return;
      }
      final lines = <String>['shared_prefs：${scan.prefs.length} 个文件'];
      for (final file in scan.prefs) {
        if (file.items.isEmpty) continue;
        lines.add('■ ${file.name}（${file.bytes} 字节，${file.items.length} 键）');
        // 凭证/网盘类键排前面：prefs 里往往几十条线程数、端口这类配置，
        // 按原顺序截断会把真正要找的 wx_*_cookie / pan_credential_* 挤到看不见。
        final ordered = <VodStorageEntry>[
          ...file.items.where((item) => _looksLikeCredential(item.key)),
          ...file.items.where((item) => !_looksLikeCredential(item.key)),
        ];
        for (final item in ordered.take(60)) {
          final mark = _looksLikeCredential(item.key) ? '★' : '·';
          // 凭证类仍只露前 12 字（要补省略号）；普通标记现在给全值，
          // 再补省略号反而会让人以为「还剩半截没看到」。
          final preview = item.preview.isEmpty
              ? ''
              : item.truncated
                  ? '「${item.preview}…」'
                  : '「${item.preview}」';
          lines.add('  $mark ${item.key} [${item.type}] ${item.length} 字 $preview');
        }
        if (ordered.length > 60) {
          lines.add('  …另有 ${ordered.length - 60} 键未显示');
        }
      }
      lines.add('files 目录：');
      for (final file in scan.files.take(20)) {
        lines.add('  ${file.name}${file.bytes >= 0 ? '（${file.bytes} 字节）' : '/'}');
      }
      setState(() => _probeOutput = lines.join('\n'));
    });
  }

  /// 导出 jar 里已登录的网盘凭证，生成可直接粘进编辑器「网盘凭证下发」的 JSON。
  ///
  /// 为什么需要这一步：jar 的 Cookie 存在它自己的 prefs 里，值是不是标准
  /// Cookie 头只有看到完整内容才能确认。导出 → 贴到云端 → 以后所有终端
  /// 都走云端下发，不必再逐台扫码。
  Future<void> _exportCredentials() async {
    await _guard(() async {
      _step('读取 prefs 完整值（含 Cookie）…');
      final scan = await VodSpiderChannel.storageScan(full: true);
      if (!scan.ok) {
        setState(() => _probeOutput = '导出失败：${scan.failure!.summary}');
        return;
      }
      // 只挑凭证类键：线程数 / 端口 / DNS 缓存这些不需要跟着下发。
      String? pickedFile;
      List<VodStorageEntry> pickedItems = const <VodStorageEntry>[];
      for (final file in scan.prefs) {
        final hits = file.items
            .where((item) => item.value.isNotEmpty && _looksLikeCredential(item.key))
            .toList(growable: false);
        if (hits.isNotEmpty) {
          pickedFile = file.name;
          pickedItems = hits;
          break;
        }
      }
      if (pickedFile == null) {
        setState(() => _probeOutput = '没有找到凭证类键。先在网盘分类里扫码登录一次再导出。');
        return;
      }
      final fileName = pickedFile;
      final json = const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
        'managed': true,
        'prefsFile': fileName,
        'entries': pickedItems
            .map((item) => <String, String>{'key': item.key, 'value': item.value})
            .toList(growable: false),
      });
      await Clipboard.setData(ClipboardData(text: json));
      setState(() {
        _probeOutput = '已复制到剪贴板（$fileName，${pickedItems.length} 个凭证键）。\n'
            '粘到编辑器「网盘凭证下发」的键值对 JSON 里保存，'
            '之后所有终端都不用再扫码。\n\n$json';
      });
    });
  }

  /// 键名像凭证的（cookie/token/auth/各网盘名）打星标，方便一眼扫到。
  static bool _looksLikeCredential(String key) {
    final lower = key.toLowerCase();
    return const <String>[
      'cookie', 'token', 'auth', 'login', 'quark', 'uc_', 'baidu',
      'ali', '115', '189', '123', 'thunder', 'pan', 'session', 'stoken',
    ].any(lower.contains);
  }

  /// 折叠 `data:image/...;base64,`：配置中心的二维码就是这种内联图片，
  /// 几十 KB 铺在屏幕上会把关键文本字段顶出可视区。
  static String _foldImages(String text, [int limit = 600]) {
    final folded = text.replaceAllMapped(
      RegExp(r'data:image/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]+'),
      (match) => '[内联图片 ${match.group(0)!.length} 字符]',
    );
    return folded.length > limit ? '${folded.substring(0, limit)}…（共 ${folded.length} 字）' : folded;
  }

  /// 单步探测：把返回原文按 600 字截断（超出部分对判断协议没帮助，
  /// 反而会把前面几步挤到屏幕外），失败原因一并保留。
  Future<void> _probeStep(
    List<String> lines,
    String label,
    Future<VodSpiderCall> Function() call,
  ) async {
    try {
      final result = await call();
      final value = _foldImages((result.value ?? '').trim());
      final shown = value.isEmpty ? '(返回空)' : value;
      lines.add('$label（${result.elapsedMs} ms）：\n$shown');
    } catch (error) {
      lines.add('$label：异常 $error');
    }
  }

  /// 自定义 action 探测：配置中心的写入口名字五花八门，
  /// 允许手输一个字符串再试一次，原始返回照样显示。
  Future<void> _probeCustomAction() async {
    final site = _selectedSite;
    if (site == null) {
      setState(() => _probeOutput = '先选中「配置中心」站点。');
      return;
    }
    final action = await TvDialogUtils.showInput(
      context: context,
      title: 'action 参数',
      hintText: '例如 save / config / setCookie',
    );
    if (action == null || action.trim().isEmpty || !mounted) return;
    final key = site.key.isEmpty ? site.id : site.key;
    await _guard(() async {
      final result = await VodSpiderChannel.action(siteKey: key, action: action.trim());
      if (!mounted) return;
      setState(() {
        _probeOutput = 'action(${action.trim()})（${result.elapsedMs} ms）：\n'
            '${_preview(result.value)}'
            '${result.failure == null ? '' : '\n\n失败：${result.failure!.summary}'}';
      });
    });
  }

  Future<void> _pickSpider(List<String> spiders) async {
    if (spiders.isEmpty) return;
    final picked = await TvDialogUtils.showSelect<String>(
      context: context,
      title: '选择爬虫类',
      items: spiders.map((name) => TvSelectItem<String>(title: name, value: name)).toList(),
      selectedValue: _selectedApi,
    );
    if (picked == null || !mounted) return;
    setState(() => _selectedApi = picked);
  }

  /// 统一处理「忙碌态 + 异常兜底」，避免每个按钮都写一遍 try/finally。
  Future<void> _guard(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyStep = null;
      _output = '执行中…';
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _output = '未捕获异常：$error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          // 探测类操作的结果只写进 _probeOutput（它自己那一块区域），
          // 不会覆盖 _output。这里必须兜底：否则底部的「输出」永远停在
          // 「执行中…」或最后一步进度文案上，用户看到的就是「卡死」。
          if (_busyStep != null || _output == '执行中…') {
            _output = '完成。结果见上方对应区域。';
          }
          _busyStep = null;
        });
      }
    }
  }

  /// 执行中途刷新「输出」，把「遍历分类 / 探测入口」这类多步操作
  /// 从「永远显示执行中」变成能看到走到第几步。
  void _step(String text) {
    if (!mounted) return;
    setState(() {
      _busyStep = text;
      _output = text;
    });
  }

  /// spider 返回的 json 可能极长，整段塞进界面会撑爆布局，截断到前 1200 字。
  String _preview(String? value) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return '(spider 返回空字符串)';
    if (text.length <= 1200) return text;
    return '${text.substring(0, 1200)}\n…（共 ${text.length} 字符，已截断）';
  }

  // --------------------------------------------------------------- 界面

  @override
  Widget build(BuildContext context) {
    final tvTheme = context.tvTheme;
    return Scaffold(
      backgroundColor: tvTheme.backgroundColor,
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(_pagePadding.ts(context)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(tvTheme),
              SizedBox(height: 20.ts(context)),
              Expanded(child: _buildBody(tvTheme)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(TvThemeData tvTheme) {
    return Row(
      children: [
        Text(
          'TVBox 宿主诊断',
          style: AppTextStyles.t20.copyWith(
            fontWeight: FontWeight.w600,
            color: tvTheme.primaryTextColor,
          ),
        ),
        SizedBox(width: 16.ts(context)),
        TvButton(
          title: '重新检测',
          size: TvButtonSize.small,
          isSecondary: true,
          onTap: _busy ? null : _runDiagnostics,
        ),
        const Spacer(),
        TvButton(
          title: '返回',
          size: TvButtonSize.small,
          isSecondary: true,
          onTap: () => Navigator.of(context).maybePop(),
        ),
      ],
    );
  }

  Widget _buildBody(TvThemeData tvTheme) {
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _card(tvTheme, '宿主环境', _buildEnvironment()),
          SizedBox(height: 16.ts(context)),
          _card(tvTheme, '云端配置', _buildCloudSection()),
          SizedBox(height: 16.ts(context)),
          _card(tvTheme, '网盘配置中心探测', _buildProbeSection()),
          SizedBox(height: 16.ts(context)),
          _card(tvTheme, '上次崩溃 / 最后动作', _buildCrashSection()),
          SizedBox(height: 16.ts(context)),
          _card(tvTheme, 'spider jar', _buildJarSection()),
          if (_inspection != null) ...[
            SizedBox(height: 16.ts(context)),
            _card(tvTheme, 'jar 内容', _buildInspection(tvTheme, _inspection!)),
          ],
          SizedBox(height: 16.ts(context)),
          _card(tvTheme, '输出', _buildOutput(tvTheme)),
        ],
      ),
    );
  }

  Widget _card(TvThemeData tvTheme, String title, Widget child) {
    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(16.ts(context)),
      decoration: BoxDecoration(
        color: tvTheme.backgroundColor.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(16.ts(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: AppTextStyles.t16.copyWith(
              fontWeight: FontWeight.w600,
              color: tvTheme.focusColor,
            ),
          ),
          SizedBox(height: 10.ts(context)),
          child,
        ],
      ),
    );
  }

  Widget _line(TvThemeData tvTheme, String label, String value) {
    return Padding(
      padding: EdgeInsets.only(bottom: 4.ts(context)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150.ts(context),
            child: Text(
              label,
              style: AppTextStyles.t14.copyWith(color: tvTheme.secondaryTextColor),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: AppTextStyles.t14.copyWith(color: tvTheme.primaryTextColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEnvironment() {
    final tvTheme = context.tvTheme;
    final diag = _diagnostics;
    if (diag == null) {
      return Text(
        '检测中…',
        style: AppTextStyles.t14.copyWith(color: tvTheme.secondaryTextColor),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _line(tvTheme, 'Android', 'API ${diag.androidSdk}（${diag.androidRelease ?? '-'}）'),
        _line(tvTheme, 'ABI', diag.abis.isEmpty ? '-' : diag.abis.join(', ')),
        _line(
          tvTheme,
          '宿主契约类',
          diag.hostClassesMissing.isEmpty
              ? '完整（Spider / Net / Json 等契约类已就位）'
              : '缺失 ${diag.hostClassesMissing.join(', ')}',
        ),
        _line(
          tvTheme,
          '运行时实现类',
          diag.runtimeClassesMissing.isEmpty
              ? '完整（OkHttp / OkDns / Auth / logger 等已编入 APK）'
              : '缺失 ${diag.runtimeClassesMissing.length} 个：'
                  '${diag.runtimeClassesMissing.join(', ')}',
        ),
        if (diag.optionalClassesMissing.isNotEmpty)
          _line(
            tvTheme,
            '可选能力',
            '未启用 ${diag.optionalClassesMissing.length} 个：'
                '${diag.optionalClassesMissing.join(', ')}',
          ),
        _line(
          tvTheme,
          'QuickJS',
          diag.quickJs.available
              ? '可用（已求值 6 × 7 = 42）'
              : diag.quickJs.installed
                  ? '已安装但求值失败：${diag.quickJs.error ?? '未知原因'}'
                  : '不可用：${diag.quickJs.error ?? '当前 ABI 未打包运行时'}',
        ),
        _line(
          tvTheme,
          '已缓存 jar',
          diag.cachedJars.isEmpty
              ? '无'
              : diag.cachedJars
                  .map((jar) => '${jar.name} (${(jar.bytes / 1024).toStringAsFixed(0)} KB'
                      '${jar.readOnly ? '，只读' : '，可写!'})')
                  .join('\n'),
        ),
      ],
    );
  }

  Widget _buildCloudSection() {
    final tvTheme = context.tvTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _cloudHint,
          style: AppTextStyles.t14.copyWith(
            color: tvTheme.primaryTextColor,
            height: 1.5,
          ),
        ),
        SizedBox(height: 10.ts(context)),
        Wrap(
          spacing: 12.ts(context),
          runSpacing: 12.ts(context),
          children: [
            TvButton(
              title: '重新读取',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy ? null : _loadCloudConfig,
            ),
            TvButton(
              title: '从云端选源',
              size: TvButtonSize.small,
              onTap: _busy ? null : _pickCloudSource,
            ),
            TvButton(
              title: '从云端选站点',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy ? null : _pickCloudSite,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildProbeSection() {
    final tvTheme = context.tvTheme;
    final site = _selectedSite;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          site == null
              ? '先在上面「从云端选站点」选中「🐮配置┃中心🐮」。'
              : '当前：${site.name}（${site.api}）· siteKey ${site.key.isEmpty ? site.id : site.key}',
          style: AppTextStyles.t14.copyWith(
            color: site == null ? tvTheme.secondaryTextColor : tvTheme.primaryTextColor,
            height: 1.5,
          ),
        ),
        SizedBox(height: 6.ts(context)),
        Text(
          '一键探测会用真实站点参数调用 home / 分类 / action，把原始返回显示出来。'
          '电视上直接拍照即可，不需要复制文本。',
          style: AppTextStyles.t14.copyWith(color: tvTheme.secondaryTextColor, height: 1.5),
        ),
        SizedBox(height: 10.ts(context)),
        Wrap(
          spacing: 12.ts(context),
          runSpacing: 12.ts(context),
          children: [
            TvButton(
              title: '一键探测配置中心',
              size: TvButtonSize.small,
              onTap: _busy ? null : _probeConfigCenter,
            ),
            TvButton(
              title: '遍历全部分类',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy || site == null ? null : _probeCategories,
            ),
            TvButton(
              title: '扫描宿主存储',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy ? null : _probeStorage,
            ),
            TvButton(
              title: '导出网盘凭证',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy ? null : _exportCredentials,
            ),
            TvButton(
              title: '自定义 action',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy || site == null ? null : _probeCustomAction,
            ),
          ],
        ),
        if (_probeOutput.isNotEmpty) ...[
          SizedBox(height: 12.ts(context)),
          Text(
            _probeOutput,
            style: AppTextStyles.t14.copyWith(
              color: tvTheme.primaryTextColor,
              height: 1.5,
            ),
          ),
        ],
      ],
    );
  }

  /// 「上次崩溃 / 最后动作」。
  ///
  /// 扫码登录时 jar 常把整个进程干掉，用户手里只有「闪退」两个字。这里把
  /// 原生侧记下的最后一步和异常堆栈原样摊开：拍一张照就能区分是 jar 自己
  /// 的线程抛了异常，还是宿主桥的问题。
  Widget _buildCrashSection() {
    final tvTheme = context.tvTheme;
    final report = _crash;
    final stage = report?.lastStage.trim() ?? '';
    final crash = report?.crash.trim() ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _line(tvTheme, '当前版本', _appVersion),
        SizedBox(height: 6.ts(context)),
        _line(tvTheme, '最后动作', stage.isEmpty ? '暂无记录' : _readableStage(stage)),
        SizedBox(height: 6.ts(context)),
        Text(
          crash.isEmpty
              ? '没有捕获到 jar 异常。若刚才确实闪退过，说明进程是被 killProcess 或'
                  '原生信号结束的 —— 上面的「最后动作」会停在崩溃前那一步。'
              : crash,
          style: AppTextStyles.t14.copyWith(
            color: crash.isEmpty ? tvTheme.secondaryTextColor : tvTheme.primaryTextColor,
            height: 1.5,
          ),
        ),
        SizedBox(height: 10.ts(context)),
        TvButton(
          title: '刷新',
          size: TvButtonSize.small,
          isSecondary: true,
          onTap: _loadCrashReport,
        ),
      ],
    );
  }

  /// `1733456789012 invoke detailContent @cfg done`
  /// → `14:22:31 invoke detailContent @cfg done`
  String _readableStage(String raw) {
    final space = raw.indexOf(' ');
    if (space <= 0) return raw;
    final ms = int.tryParse(raw.substring(0, space));
    if (ms == null) return raw;
    final at = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(at.hour)}:${two(at.minute)}:${two(at.second)} ${raw.substring(space + 1)}';
  }

  Widget _buildJarSection() {
    final tvTheme = context.tvTheme;
    final inspection = _inspection;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _line(tvTheme, '地址', _jarUrl.isEmpty ? '未填写' : _jarUrl),
        _line(tvTheme, 'ext', _ext.isEmpty ? '未填写' : _ext),
        _line(tvTheme, '爬虫类', _selectedApi ?? '未选择'),
        SizedBox(height: 10.ts(context)),
        Wrap(
          spacing: 12.ts(context),
          runSpacing: 12.ts(context),
          children: [
            TvButton(
              title: '填写 jar 地址',
              size: TvButtonSize.small,
              onTap: _busy ? null : _editJarUrl,
            ),
            TvButton(
              title: '填写 ext',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _busy ? null : _editExt,
            ),
            TvButton(
              title: '检查 jar',
              size: TvButtonSize.small,
              onTap: _busy ? null : _inspectJar,
            ),
            TvButton(
              title: '选择爬虫类',
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: (_busy || inspection == null || inspection.spiders.isEmpty)
                  ? null
                  : () => _pickSpider(inspection.spiders),
            ),
            TvButton(
              title: '加载并调 homeContent',
              size: TvButtonSize.small,
              onTap: _busy ? null : _prepareAndCall,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildInspection(TvThemeData tvTheme, VodJarInspection inspection) {
    if (!inspection.ok) {
      return Text(
        inspection.failure!.summary,
        style: AppTextStyles.t14.copyWith(color: Colors.redAccent),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _line(tvTheme, '大小', '${(inspection.bytes / 1024).toStringAsFixed(0)} KB'),
        _line(tvTheme, '只读', inspection.readOnly ? '是（满足 Android 14 要求）' : '否（会加载失败）'),
        _line(tvTheme, 'dex 数量', '${inspection.dexCount}'),
        _line(
          tvTheme,
          '自带 Spider 基类',
          inspection.bundlesBaseClass ? '是（自包含 jar）' : '否（依赖宿主，正常）',
        ),
        _line(
          tvTheme,
          '爬虫类',
          inspection.spiders.isEmpty ? '无' : inspection.spiders.join(', '),
        ),
        if (_preparation != null && _preparation!.ok)
          _line(
            tvTheme,
            '实例化',
            '${_preparation!.className} 成功，init: ${_preparation!.initModes.join(' + ')}',
          ),
        if (_callResult != null && _callResult!.ok)
          _line(tvTheme, '调用耗时', '${_callResult!.elapsedMs} ms'),
      ],
    );
  }

  Widget _buildOutput(TvThemeData tvTheme) {
    return Text(
      _output.isEmpty ? '（暂无）' : _output,
      style: AppTextStyles.t14.copyWith(
        color: tvTheme.primaryTextColor,
        height: 1.5,
      ),
    );
  }
}
