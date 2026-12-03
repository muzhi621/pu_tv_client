import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';
import 'package:pure_live/core/common/http_client.dart';
import 'package:pure_live/core/utils/hive_pref_util.dart';
import 'package:pure_live/modules/live/iptv/services/iptv_import_manager.dart';
import 'package:pure_live/services/settings/settings.dart';
import 'package:pure_live/services/vod/vod_config.dart';
import 'package:pure_live/services/vod/vod_jar_warmer.dart';
import 'package:pure_live/services/vod/vod_spider_channel.dart';
import 'package:pure_live/services/vod/tvbox_config_loader.dart';
import 'remote_config_model.dart';
import 'remote_config_store.dart';

/// 云端配置下发客户端（需求文档 FR-03）。
///
/// 三条铁律：
/// 1. 只在 `AppInitializer.initialize()` 的迁移之后、`runApp()` 之前注入，
///    否则首帧菜单/弹窗会读到旧值。
/// 2. apply 必须通过各 controller 的 update / 专用方法同时写内存 state 与
///    Hive；只写 Hive 会被 provider 的旧 state 回写覆盖。
/// 3. 任何网络/解析失败都静默降级本地缓存或内置 seed，绝不阻断看电视。
class RemoteConfigService {
  const RemoteConfigService._();

  static RemoteConfigDocument? _current;
  static bool _bootstrapped = false;

  /// 首次同步 / 心跳的网络上限。
  ///
  /// 曾设为 1500ms：电视盒子冷启动 + EdgeOne 函数冷启动叠加时经常超时，
  /// 而超时是静默降级的——终端会一直用（可能为空的）本地缓存，表现就是
  /// 「云端显示下发成功，电视上什么都没有」。这里放宽到 8 秒，宁可慢一拍
  /// 也不能拿不到配置。
  static const Duration _networkTimeout = Duration(seconds: 8);

  /// 配置文档每次成功 apply 后自增。页面可监听它，在后台同步到新配置时
  /// 重建（否则页面只在 initState 读一次，会永远停在启动瞬间的空状态）。
  static final ValueNotifier<int> appliedRevision = ValueNotifier<int>(0);

  /// 云端下发的 IPTV 源在终端固定写成一个播放列表，便于重复导入时覆盖。
  static const String _cloudIptvProvider = 'cloud_iptv';
  static String? _cachedAppVersion;

  static RemoteConfigDocument? get current => _current;

  static String get _locale => PlatformDispatcher.instance.locale.languageCode;

  static Map<String, dynamic> _section(String name) =>
      _current?.section(name) ?? <String, dynamic>{};

  static Map<String, dynamic> _sub(String sectionName, String name) =>
      _current?.subsection(sectionName, name) ?? <String, dynamic>{};

  // ------------------------------------------------------------------
  // 冷启动注入
  // ------------------------------------------------------------------

  /// 冷启动注入：只应用本地缓存，**不等网络**。
  ///
  /// 曾经在 runApp 之前 `await syncNow()`，网络上限 8 秒，于是电视盒子冷启动
  /// 会先黑屏 8~10 秒才出画面——用户的原话是「打开会黑屏 10s」。配置不是首帧
  /// 的硬依赖：导航三大类是内置的，页面各自有默认值与空态，所以这里只读缓存
  /// （纯本地，毫秒级），真正的网络同步交给首帧之后的 [startHeartbeat]。
  ///
  /// 顺序仍是「迁移之后、runApp 之前」，避免首帧读到旧菜单/旧弹窗。
  static Future<void> bootstrap() async {
    if (_bootstrapped) return;
    _bootstrapped = true;
    try {
      // 先用本地缓存生效，保证断网/首次无网也能拿到上次配置。
      final cached = RemoteConfigStore.readDocument();
      if (cached != null) {
        _current = cached;
        await _apply(cached);
      }
    } catch (error) {
      debugPrint('[RemoteConfig] bootstrap 已降级到本地配置: $error');
    }
  }

  /// 拉取一次云端配置。304 / 超时 / 解析失败均静默返回，不抛异常。
  ///
  /// [force] 为 true 时不带 `since`，强制云端回全量文档。用于「重新获取配置」
  /// 按钮与本地缓存明显不完整时的自愈，避免被 304 永久锁死。
  static Future<void> syncNow({bool force = false}) async {
    final endpoint = RemoteConfigStore.endpoint;
    if (endpoint.isEmpty) return; // 未配置 = 纯本地运行
    try {
      final cached = RemoteConfigStore.readDocument();
      // 本地文档「引用了库却没有任何展开内容」时同样强制全量：这种情况几乎
      // 只会在早期一次失败的下发里出现，而它的 revision 已经追平云端，
      // 不强制的话 `since` 会一直命中 304，页面永远是空态。
      final revision = (force || _isIncomplete(cached)) ? 0 : RemoteConfigStore.revision;
      final document = await _fetch(endpoint, RemoteConfigStore.token, revision);
      if (document == null) return;
      if (document.revision < RemoteConfigStore.revision) return; // 防倒退
      _current = document;
      // 先落地到内存再持久化：apply 抛异常时不推进本地 revision，下次还能重试。
      await _apply(document);
      await RemoteConfigStore.saveDocument(document);
      appliedRevision.value = document.revision;
    } catch (error) {
      debugPrint('[RemoteConfig] 同步失败，沿用本地配置: $error');
    }
  }

  /// 本地缓存文档是否「有引用、无内容」。
  ///
  /// `vod.sourceIds` / `iptv.packageIds` 是云端按资源库实时展开的输入，
  /// 有引用却没有展开结果，说明上次拿到的是一份没有库里数据的文档。
  static bool _isIncomplete(RemoteConfigDocument? document) {
    if (document == null) return true;
    if (document.sections.isEmpty) return true;
    final vod = document.section('vod');
    final iptv = document.section('iptv');
    final hasVodRefs = vod['sourceIds'] is List && (vod['sourceIds'] as List).isNotEmpty;
    final hasVodContent = vod['sites'] is List && (vod['sites'] as List).isNotEmpty;
    final hasIptvRefs = iptv['packageIds'] is List && (iptv['packageIds'] as List).isNotEmpty;
    final hasIptvContent = iptv['channels'] is List && (iptv['channels'] as List).isNotEmpty;
    return (hasVodRefs && !hasVodContent) || (hasIptvRefs && !hasIptvContent);
  }

  /// 强制全量同步：忽略 `since`，并把结果立刻应用到内存。
  /// 供「重新获取配置」按钮与诊断页使用。
  static Future<void> forceSync() => syncNow(force: true);

  // ------------------------------------------------------------------
  // 轻量心跳（App 首帧之后启动）
  // ------------------------------------------------------------------

  static Timer? _heartbeatTimer;

  /// 启动 3 分钟定时同步 + 「回到前台立即同步」监听。
  ///
  /// 15 分钟在「编辑器点完下发、马上走到电视前看」的场景里等于没同步：用户
  /// 看到的就是「显示下发成功但终端还是空的」。无变更时云端直接 304，流量
  /// 可以忽略，所以把间隔压到 3 分钟。
  ///
  /// 复用现有 [syncNow]：`GET /api/config?since=...`，云端无变更即 304，流量极小，
  /// 不新增任何 API 路径。幂等：以 [_heartbeatTimer] 为标记，重复调用不会重复建
  /// Timer、也不会重复注册 observer。
  ///
  /// 调用时机应在 WidgetsBinding 就绪之后（本项目挂在 runApp 首帧之后）；内部再
  /// 兜底一次 ensureInitialized，绝不影响「bootstrap 必须在 runApp 之前」的既有顺序。
  static void startHeartbeat() {
    if (_heartbeatTimer != null) return;
    WidgetsFlutterBinding.ensureInitialized();

    // 首帧已经画出来了，此刻立刻同步一次：bootstrap 只应用了本地缓存，
    // 云端的新配置必须在这一刻补上，否则要等 3 分钟才生效。
    try {
      unawaited(syncNow());
    } catch (error) {
      debugPrint('[RemoteConfig] 首帧同步异常（已忽略）: $error');
    }

    // syncNow 内部已全程 try/catch 静默降级；定时回调再包一层，杜绝未捕获异常。
    _heartbeatTimer = Timer.periodic(const Duration(minutes: 3), (_) {
      try {
        unawaited(syncNow());
      } catch (error) {
        debugPrint('[RemoteConfig] 心跳同步异常（已忽略）: $error');
      }
    });

    // WidgetsBinding 会强引用已注册的 observer，无需另存；幂等由上面的 guard 保证。
    WidgetsBinding.instance.addObserver(_RemoteConfigLifecycleObserver());
  }

  static Future<RemoteConfigDocument?> _fetch(String endpoint, String token, int revision) async {
    final base = endpoint.replaceAll(RegExp(r'/+$'), '');
    try {
      final version = await _appVersion();
      final query = <String, dynamic>{
        // 首次启动不带 since：新设备文档 revision 从 1 起，带 since=0 会命中 304。
        if (revision > 0) 'since': revision,
        'deviceId': RemoteConfigStore.deviceId,
        if (version.isNotEmpty) 'appVersion': version,
      };
      final response = await HttpClient.instance.dio
          .get<dynamic>(
            '$base/api/config',
            queryParameters: query,
            options: Options(
              responseType: ResponseType.json,
              // 304 是预期的「未变更」，不能让 Dio 当成异常。
              validateStatus: (code) => code == 200 || code == 304,
              headers: <String, String>{
                'Accept': 'application/json',
                'Cache-Control': 'no-cache',
                if (token.isNotEmpty) 'Authorization': 'Bearer $token',
              },
            ),
          )
          .timeout(_networkTimeout);
      if (response.statusCode == 304) return null;
      final data = response.data;
      final Map<String, dynamic> json;
      if (data is String) {
        json = Map<String, dynamic>.from(jsonDecode(data) as Map);
      } else if (data is Map) {
        json = Map<String, dynamic>.from(data);
      } else {
        throw const FormatException('配置响应不是 JSON 对象');
      }
      return RemoteConfigDocument.fromJson(json);
    } catch (error) {
      debugPrint('[RemoteConfig] 请求失败（静默降级）: $error');
      return null;
    }
  }

  // ------------------------------------------------------------------
  // 按节 apply：只改 managed:true 的节
  // ------------------------------------------------------------------

  static Future<void> _apply(RemoteConfigDocument document) async {
    if (!HivePrefUtil.isInitialized) return;

    final anyManaged = document.sections.values.any(
      (value) => value is Map && value['managed'] == true,
    );
    if (anyManaged) {
      _backupLocalOnce();
    } else {
      final snapshot = RemoteConfigStore.consumeLocalSnapshot();
      if (snapshot != null) _restoreLocal(snapshot);
    }

    // 站点白名单：关闭斗鱼后冷启动不再有斗鱼页签。
    if (document.managed('sites')) {
      final ids = rcStringList(document.section('sites')['enabledSiteIds']);
      // 空列表绝不写入：global_room_push.dart 的 .first 会抛错。
      if (ids.isNotEmpty) SettingsService.to.fav.applyRemoteSiteWhitelist(ids);
    }

    // 导航白名单与顺序。groups / defaultGroupId 独立于白名单传入：线上旧配置
    // 只有 7 项 railMenuIds、无 groups，也要走一遍解析以回退内置四大类分组，
    // 保证 4 个一级块始终可见。
    if (document.managed('navigation')) {
      final navigation = document.section('navigation');
      final ids = rcStringList(navigation['railMenuIds']);
      SettingsService.to.app.applyRemoteNavigation(
        railMenuIds: ids,
        sidebarExpanded: navigation.containsKey('sidebarExpanded')
            ? rcBool(navigation['sidebarExpanded'], false)
            : null,
        groups: navigation['groups'],
        defaultGroupId: navigation['defaultGroupId'],
      );
    }

    // 启动页与更新开关写进 AppSettingsModel（state + Hive 一起写）。
    final startupManaged = document.managed('startup');
    final updateManaged = document.managed('update');
    if (startupManaged || updateManaged) {
      final startup = document.section('startup');
      final update = document.section('update');
      SettingsService.to.app.applyRemoteStartupAndUpdate(
        showSplashPage: startupManaged && startup.containsKey('showSplashPage')
            ? rcBool(startup['showSplashPage'], true)
            : null,
        enableAutoCheckUpdate: updateManaged && update.containsKey('autoCheck')
            ? rcBool(update['autoCheck'], true)
            : null,
      );
    }

    // IPTV 频道列表写 Drift，必须在 runApp 之前完成。任何异常都不能阻断启动。
    try {
      await _applyIptv(document);
    } catch (error) {
      debugPrint('[RemoteConfig] IPTV 下发失败（沿用本地列表）: $error');
    }

    // EPG 源地址（XMLTV）由云端下发，落到 Hive 供 EPG 模块读取。
    // 单独 try：EPG 不可用时不影响频道列表与播放。
    try {
      final epg = document.section('iptv');
      await RemoteConfigStore.setEpgUrl((epg['epgUrl'] ?? '').toString());
    } catch (error) {
      debugPrint('[RemoteConfig] EPG 地址下发失败（沿用上次缓存）: $error');
    }

    // IPTV 请求头（UA / Referer / Cookie）改由云端下发，电视端已无编辑入口。
    // 单独 try：写失败只影响少数需要防盗链的源，不阻断播放。
    try {
      _applyIptvHeaders(document);
    } catch (error) {
      debugPrint('[RemoteConfig] IPTV 请求头下发失败（沿用本地值）: $error');
    }

    // 网盘凭证（sections.pan）：jar 的登录态只认自己的 prefs，云端下发后由
    // 原生侧写回同名文件，终端因此不必逐台扫码。单独 try：写失败只影响网盘
    // 站点，绝不能阻断启动。
    try {
      await _applyPanCredentials(document);
    } catch (error) {
      debugPrint('[RemoteConfig] 网盘凭证下发失败（沿用上次已写入的凭证）: $error');
    }

    // TVBox 直连源：同步套用上次成功缓存，网络刷新放后台。
    // 失败时 _resolvedVod 保持云端 sites，绝不阻断首帧。
    try {
      prepareVodUrlSources();
    } catch (error) {
      debugPrint('[RemoteConfig] TVBox 直连源准备失败（沿用云端站点）: $error');
    }

    // 影音爬虫包预热：配置一到就把 csp_ 站点要用的 jar 下到本地，用户点开
    // 影音时不用再等下载（见 VodJarWarmer）。内部自带节流/重试且不抛异常，
    // 这里 fire-and-forget 即可，绝不能拖慢启动或心跳。
    unawaited(VodJarWarmer.warm(vod));

    // 首页壁纸（全局背景）：独立于 navigation.managed，只看 wallpaper.enabled。
    // 与 exitDialog 同一策略——seed 的 navigation.managed 默认为 false，不应因为
    // 想下发一张壁纸就整节接管导航白名单。
    try {
      _applyWallpaper(document);
    } catch (error) {
      debugPrint('[RemoteConfig] 壁纸下发失败（沿用本地壁纸）: $error');
    }
  }

  /// 应用云端壁纸到全局背景。
  ///
  /// - enabled + 合法 http(s) 地址：首次应用前保存本地背景快照，再设置为
  ///   networkImage，并按云端配置覆盖模糊 / 遮罩 / boxFit。
  /// - 关闭或无地址：若之前应用过云端壁纸（存在快照），还原用户本地背景。
  ///
  /// 幂等：以 URL + 样式签名做 stamp，心跳/前台恢复重复 apply 时跳过，
  /// 避免反复 setNetworkImage 触发图片重下载与电视上的闪屏。
  static void _applyWallpaper(RemoteConfigDocument document) {
    // 极早期（迁移未完成）SettingsService 可能未就绪，跳过；下次心跳会补上。
    if (!SettingsService.to.isInitialized) return;
    // 不提前 return：wallpaper 节缺失（旧文档）时 _sub 返回 {}，下方 active=false，
    // 会走到还原分支——这样云端后来撤掉壁纸配置时，本地背景也能恢复。
    final wallpaper = _sub('navigation', 'wallpaper');

    final enabled = rcBool(wallpaper['enabled'], false);
    final rawUrl = rcString(wallpaper['imageUrl'], '');
    final url = rawUrl.trim();
    final isHttpUrl = url.startsWith('http://') || url.startsWith('https://');
    final active = enabled && isHttpUrl;

    if (!active) {
      final snapshot = RemoteConfigStore.readWallpaperSnapshot();
      if (snapshot != null) {
        SettingsService.to.bg.importFromJson(snapshot);
        RemoteConfigStore.clearWallpaperSnapshot();
        _appliedWallpaperStamp = '';
      }
      return;
    }

    final boxFit = _boxFitFromString(rcString(wallpaper['boxFit'], 'cover'));
    final blurSigma = rcInt(wallpaper['blurSigma'], 0).clamp(0, 60).toDouble();
    final maskOpacity = rcInt(wallpaper['maskOpacityPercent'], 35).clamp(0, 100) / 100.0;
    final stamp = '$url|$boxFit|$blurSigma|$maskOpacity';
    if (_appliedWallpaperStamp == stamp) return;

    // 首次应用前存本地快照（before 覆盖），关闭下发时还原。
    RemoteConfigStore.saveWallpaperSnapshotOnce(SettingsService.to.bg.toJson());
    final bg = SettingsService.to.bg;
    bg.setNetworkImage(url);
    bg.setBoxFit(boxFit);
    bg.setBlurSigma(blurSigma);
    bg.setMaskOpacity(maskOpacity);
    _appliedWallpaperStamp = stamp;
  }

  /// 进程内记录上次应用的壁纸签名；冷启动时从缓存文档 apply 会重新设置一次，
  /// 但那时本地背景已被上次下发写成同一张图，setNetworkImage 是幂等的。
  static String _appliedWallpaperStamp = '';

  /// 云端 boxFit 字符串到 Flutter BoxFit 的安全映射，非法值回退 cover。
  static BoxFit _boxFitFromString(String value) {
    switch (value) {
      case 'contain':
        return BoxFit.contain;
      case 'fill':
        return BoxFit.fill;
      case 'fitWidth':
        return BoxFit.fitWidth;
      case 'fitHeight':
        return BoxFit.fitHeight;
      case 'scaleDown':
        return BoxFit.scaleDown;
      case 'none':
        return BoxFit.none;
      case 'cover':
      default:
        return BoxFit.cover;
    }
  }


  /// 读取包内版本号，仅用于云端设备列表展示；失败不影响启动。
  static Future<String> _appVersion() async {
    if (_cachedAppVersion != null) return _cachedAppVersion!;
    try {
      final raw = await rootBundle.loadString('assets/version.json');
      final decoded = jsonDecode(raw);
      _cachedAppVersion = decoded is Map ? (decoded['version'] ?? '').toString() : '';
    } catch (_) {
      _cachedAppVersion = '';
    }
    return _cachedAppVersion!;
  }

  /// 把云端 iptv 节写成本地播放列表。
  ///
  /// 复用 IptvImportManager 而不是裸写 Drift：这样能自动获得 M3U/TXT 解析、
  /// 稳定频道 ID（收藏/隐藏不丢）、事务写入与失效频道清理。冷启动注入保证首帧
  /// 的 IptvSite.getCategores() 读到的就是新数据，无需 invalidate provider。
  static Future<void> _applyIptv(RemoteConfigDocument document) async {
    final iptv = document.section('iptv');
    if (iptv['managed'] != true) return;
    final rawChannels = iptv['channels'];
    if (rawChannels is! List || rawChannels.isEmpty) return;

    // 冷启动会先用缓存文档 apply 一次、再 apply 新文档，用标记保证导入幂等。
    final stamp = '${RemoteConfigStore.deviceId}:${document.revision}:${rawChannels.length}';
    if (RemoteConfigStore.iptvStamp == stamp) return;

    final grouped = <String, List<Map<String, String>>>{};
    for (final item in rawChannels) {
      if (item is! Map) continue;
      final name = (item['name'] ?? '').toString().trim();
      final url = (item['url'] ?? '').toString().trim();
      if (name.isEmpty || url.isEmpty) continue;
      final group = (item['group'] ?? '').toString().trim();
      final key = group.isEmpty ? '未分组' : group;
      grouped.putIfAbsent(key, () => <Map<String, String>>[])
          .add(<String, String>{'name': name, 'url': url});
    }
    if (grouped.isEmpty) return;

    // TXT genre 格式：分组行 + 名称,地址 行，与项目内置 TxtParser 完全兼容。
    final buffer = StringBuffer();
    grouped.forEach((group, channels) {
      buffer.writeln('$group,#genre#');
      for (final channel in channels) {
        buffer.writeln('${channel['name']},${channel['url']}');
      }
    });

    final ok = await IptvImportManager().importFromWebString(
      buffer.toString(),
      '$_cloudIptvProvider.txt',
      forceUpdate: true,
      showTips: false,
    );
    if (ok) await RemoteConfigStore.setIptvStamp(stamp);
  }

  /// 应用云端下发的 IPTV 请求头（UA / Referer / Cookie）。
  ///
  /// 这三项在本地是「最后一次生效值」，被拉流、播放兜底、手机遥控页三处共用；
  /// 云端接管后电视端没有编辑入口，所以这里直接把云端值写进同一份状态，消费方
  /// 无需任何改动。
  ///
  /// 判定规则（有意选择「非空才覆盖」）：
  /// - `iptv.requestHeaders` 缺席（旧文档）：整段跳过。
  /// - 某个字段为空：**保留本地值**，不写。升级到本版本后终端上可能已经有
  ///   用户在用的 Referer/UA，云端还没配就被清空会直接打断这些源的播放；
  ///   而「配错想撤掉」的场景，把值改成新的即可，不需要清空。
  /// - 值未变化时不写入，避免心跳每次触发整页重建。
  static void _applyIptvHeaders(RemoteConfigDocument document) {
    if (!SettingsService.to.isInitialized) return;
    final raw = document.section('iptv')['requestHeaders'];
    if (raw is! Map) return;

    String read(String key) => (raw[key] ?? '').toString().trim();

    final current = SettingsService.to.iptvState;
    final iptv = SettingsService.to.iptv;

    final userAgent = read('userAgent');
    if (userAgent.isNotEmpty && current.customIptvUserAgent != userAgent) {
      iptv.setCustomIptvUserAgent(userAgent);
    }
    final referer = read('referer');
    if (referer.isNotEmpty && current.customIptvReferer != referer) {
      iptv.setCustomIptvReferer(referer);
    }
    final cookie = read('cookie');
    if (cookie.isNotEmpty && current.customIptvCookie != cookie) {
      iptv.setCustomIptvCookie(cookie);
    }
  }

  /// sections.pan → jar 的 SharedPreferences。
  ///
  /// 加固 jar 把各网盘登录态存在自己命名的 prefs 文件里（实测
  /// `NewWxovFw_preferences.xml` 的 `wx_quark_cookie`），既不读 `ext`、也不写
  /// WebView CookieStore。云端只负责「存什么」，写到哪个文件、哪些键由配置
  /// 决定，换一个 jar 只改配置、不用发版。
  ///
  /// 关闭 managed 时**不清理**已经写入的凭证：直接抹掉会让正在用的账号突然
  /// 掉线，而关掉下发通常只是「先别覆盖」。
  static Future<void> _applyPanCredentials(RemoteConfigDocument document) async {
    if (!VodSpiderChannel.isSupported) return;
    final pan = document.section('pan');
    if (!rcBool(pan['managed'], false)) return;

    // 云端把账号引用展开成 targets（每个 prefs 文件一组）：夸克与百度可以同时下发。
    final targets = <VodPrefsTarget>[];
    final rawTargets = pan['targets'];
    if (rawTargets is List) {
      for (final item in rawTargets) {
        if (item is! Map) continue;
        final file = (item['prefsFile'] ?? '').toString().trim();
        final entries = _panEntries(item['entries']);
        if (file.isEmpty || entries.isEmpty) continue;
        targets.add(VodPrefsTarget(prefsFile: file, entries: entries));
      }
    }
    // 老格式兜底：v3.0.67 及更早的服务端只下发单目标。
    if (targets.isEmpty) {
      final file = (pan['prefsFile'] ?? '').toString().trim();
      final entries = _panEntries(pan['entries']);
      if (file.isNotEmpty && entries.isNotEmpty) {
        targets.add(VodPrefsTarget(prefsFile: file, entries: entries));
      }
    }
    if (targets.isEmpty) return;

    // 先落本地：即使这次写 prefs 失败，下次启动也能拿这份配置重试。
    await RemoteConfigStore.setPanCredentials(jsonEncode(<String, dynamic>{
      'managed': true,
      'targets': targets
          .map((target) => <String, dynamic>{
                'prefsFile': target.prefsFile,
                'entries': target.entries
                    .map((entry) => <String, String>{
                          'key': entry.key,
                          'value': entry.value,
                        })
                    .toList(growable: false),
              })
          .toList(growable: false),
    }));

    final result = await VodSpiderChannel.applyPrefs(targets: targets);
    if (!result.ok) {
      debugPrint('[RemoteConfig] 网盘凭证写入失败: ${result.failure?.summary}');
    } else {
      debugPrint('[RemoteConfig] 网盘凭证已写入 ${targets.length} 个 prefs 文件'
          '（${result.written} 个键）');
    }
  }

  /// 把 `entries`（`[{key,value}]`）解析成强类型列表；非法项直接跳过。
  static List<VodPrefsEntry> _panEntries(Object? raw) {
    if (raw is! List) return const <VodPrefsEntry>[];
    final entries = <VodPrefsEntry>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final key = (item['key'] ?? '').toString().trim();
      if (key.isEmpty) continue;
      entries.add(VodPrefsEntry(key: key, value: (item['value'] ?? '').toString()));
    }
    return entries;
  }

  static void _backupLocalOnce() {
    final app = SettingsService.to.appState;
    final fav = SettingsService.to.favState;
    RemoteConfigStore.saveLocalSnapshotOnce(<String, dynamic>{
      'savedMenuIds': app.savedMenuIds,
      'sidebarExpanded': app.sidebarExpanded,
      'showSplashPage': app.showSplashPage,
      'enableAutoCheckUpdate': app.enableAutoCheckUpdate,
      'hotAreasList': fav.hotAreasList,
      'siteCatalogMigration': fav.siteCatalogMigration,
    });
  }

  static void _restoreLocal(Map<String, dynamic> snapshot) {
    SettingsService.to.app.restoreLocalSettings(
      savedMenuIds: rcStringList(snapshot['savedMenuIds']),
      sidebarExpanded: rcBool(snapshot['sidebarExpanded'], false),
      showSplashPage: rcBool(snapshot['showSplashPage'], true),
      enableAutoCheckUpdate: rcBool(snapshot['enableAutoCheckUpdate'], true),
    );
    SettingsService.to.fav.restoreLocalSiteCatalog(
      rcStringList(snapshot['hotAreasList']),
      rcInt(snapshot['siteCatalogMigration'], 0),
    );
  }

  // ------------------------------------------------------------------
  // 导航栏（home_provider 读取）
  // ------------------------------------------------------------------

  /// 云端接管时，sideMenuList 必须使用显式数组，不能走 normalizeMenuIds
  /// （它会把缺失的 known id 全部补回，白名单会失效）。
  static bool get navigationManaged => _current?.managed('navigation') ?? false;

  // ------------------------------------------------------------------
  // 一级导航分组（四大类；home_provider / home_page 读取）
  // ------------------------------------------------------------------

  /// 合法的四个一级块 id，与云端 navigation.groups 契约一致。
  static const Set<String> navGroupIds = <String>{'iptv', 'vod', 'live', 'settings'};

  /// 启动默认选中的一级块。云端 navigation.defaultGroupId 缺失 / 非法时回退
  /// iptv，保证线上旧配置（无该字段的 7 项白名单）也能平滑升级。
  static String get navigationDefaultGroupId {
    final raw = _section('navigation')['defaultGroupId'];
    final id = raw is String ? raw.trim().toLowerCase() : '';
    return navGroupIds.contains(id) ? id : 'iptv';
  }

  /// 云端 navigation.groups 原始数组；缺失 / 类型错误返回空数组，由 home_provider
  /// 解析并回退内置四大类分组。不设 managed 门槛：_current 在 syncNow 里无条件
  /// 赋值，导航节是否整节接管都不影响分组读取（线上旧配置无 groups 亦返回空）。
  static List<dynamic> get navigationGroupsRaw {
    final raw = _section('navigation')['groups'];
    return raw is List ? raw : const <dynamic>[];
  }

  // ------------------------------------------------------------------
  // TVBox 影音（影音板块读取）
  // ------------------------------------------------------------------

  /// 云端已把「设备引用哪些源」展开成扁平的 sources / sites，
  /// 这里直接读，终端不需要再关心资源库与 id 引用。
  /// 未接管（`managed` 缺失）时返回空配置，影音板块走原有局域网推送路径。
  ///
  /// 双轨：若源标记为 url 模式且已解析成功，返回替换过站点的版本；
  /// 否则原样返回云端文档，行为与升级前完全一致。
  static VodConfig? _resolvedVod;
  static final TvboxConfigLoader _vodLoader = TvboxConfigLoader();

  /// url 源后台刷新的代号。_apply 会被 bootstrap / 每次心跳 / forceSync /
  /// 前台 resumed 反复触发，旧一轮未完成时新一轮又起；只有代号最新的那轮
  /// 才允许写回 _resolvedVod，避免新配置被上一轮的旧结果倒退覆盖。
  static int _vodRefreshGeneration = 0;
  static Future<void>? _vodRefreshing;

  static VodConfig get vod =>
      _resolvedVod ?? VodConfig.fromSection(_section('vod'));

  /// url 模式的源：先用上次成功缓存替换站点（同步，首帧即可用），
  /// 再后台拉取最新配置。任何失败都保留云端已展开的 sites 作为兜底。
  /// 该方法不 await 网络，`_apply` 在 runApp 之前执行，绝不能拖慢启动。
  static void prepareVodUrlSources() {
    final base = VodConfig.fromSection(_section('vod'));
    final targets = base.sources.where((source) => source.isUrlMode).toList();
    if (targets.isEmpty) {
      _resolvedVod = null;
      return;
    }
    final cached = <String, TvboxConfigResult>{};
    for (final source in targets) {
      final result = TvboxConfigLoader.cached(source.url, source.id);
      if (result != null) cached[source.id] = result;
    }
    _resolvedVod = TvboxConfigLoader.apply(base, cached);

    // 后台刷新：成功后更新内存结果，下一次心跳同步 / 冷启动即完全生效。
    // fire-and-forget 但内部必须自带 try/catch（这里是 async 闭包，异常不会
    // 传播到调用方，漏掉就成了 uncaught error）。
    final generation = ++_vodRefreshGeneration;
    final running = _vodRefreshing;
    if (running != null) return; // 上一轮还没拉完，不重复发起整批请求
    final future = _refreshVodUrlSources(base, targets, generation);
    _vodRefreshing = future;
    unawaited(future.whenComplete(() {
      if (identical(_vodRefreshing, future)) _vodRefreshing = null;
    }));
  }

  static Future<void> _refreshVodUrlSources(
    VodConfig base,
    List<VodSource> targets,
    int generation,
  ) async {
    try {
      final fresh = <String, TvboxConfigResult>{};
      for (final source in targets) {
        final result = await _vodLoader.fetch(source.url, source.id);
        if (result != null) fresh[source.id] = result;
      }
      // 只有最新一轮能写回：旧轮即使拉完也不能覆盖新配置解析出的结果。
      if (generation != _vodRefreshGeneration) return;
      if (fresh.isNotEmpty) {
        _resolvedVod = TvboxConfigLoader.apply(base, fresh);
        // url 模式下 jar 地址是这次解析配置才拿到的，所以补一次预热。
        unawaited(VodJarWarmer.warm(vod));
      }
    } catch (error, stack) {
      // 刷新失败沿用缓存/云端 sites，绝不让 fire-and-forget 冒未捕获异常。
      debugPrint('[RemoteConfig] url 源后台刷新失败（沿用缓存）: $error\n$stack');
    }
  }

  // ------------------------------------------------------------------
  // 协议（路由守卫与协议页读取）
  // ------------------------------------------------------------------

  static bool get agreementRequired {
    final startup = _section('startup');
    if (startup['managed'] != true) return false;
    final agreement = _sub('startup', 'agreement');
    if (!rcBool(agreement['enabled'], true)) return false;
    final required = rcInt(agreement['requiredVersion'], 1);
    return RemoteConfigStore.agreementAcceptedVersion < required;
  }

  static String get agreementTitle =>
      rcLocalized(_sub('startup', 'agreement')['titleI18n'], _locale);

  static String get agreementBody =>
      rcLocalized(_sub('startup', 'agreement')['bodyI18n'], _locale);

  static Future<void> markAgreementAccepted() async {
    final required = rcInt(_sub('startup', 'agreement')['requiredVersion'], 1);
    await RemoteConfigStore.setAgreementAcceptedVersion(required);
  }

  // ------------------------------------------------------------------
  // 公告（首页首帧后读取）
  // ------------------------------------------------------------------

  static bool get noticeEnabled {
    if (_section('startup')['managed'] != true) return false;
    return rcBool(_sub('startup', 'notice')['enabled'], false);
  }

  static String get noticeMode => rcString(_sub('startup', 'notice')['mode'], 'once_per_revision');

  /// 解析异常也返回 true：宁可让公告可关闭，也不能把用户卡在主界面外。
  static bool get noticeDismissible => rcBool(_sub('startup', 'notice')['dismissible'], true);

  static String get noticeTitle => rcLocalized(_sub('startup', 'notice')['titleI18n'], _locale);

  static String get noticeBody => rcLocalized(_sub('startup', 'notice')['bodyI18n'], _locale);

  static bool get shouldShowNotice {
    if (!noticeEnabled || noticeMode == 'never') return false;
    if (noticeMode == 'always') return true;
    return RemoteConfigStore.noticeShownRevision != (_current?.revision ?? 0);
  }

  static Future<void> markNoticeShown() async {
    await RemoteConfigStore.setNoticeShownRevision(_current?.revision ?? 0);
  }

  // ------------------------------------------------------------------
  // 退出确认弹窗（首页 PopScope 读取，对齐 notice* 的写法与兜底语义）
  // ------------------------------------------------------------------

  /// 仅看 exitDialog.enabled（缺省 false）：不设 startup.managed 门槛。
  /// _section/_sub 读的是 _current 完整文档，syncNow 会无条件赋值；_apply 里的
  /// managed 只控制是否把整节写进 AppSettingsModel，不会删掉 startup 节。云端
  /// seed 的 startup.managed 保持 false，避免一改就把协议页/公告/闪屏整节接管。
  /// enabled=false 时零影响，沿用本地原有弹窗。
  static bool get exitDialogEnabled =>
      rcBool(_sub('startup', 'exitDialog')['enabled'], false);

  /// always | once_per_revision | never。缺省兜底为 always，与本地「每次返回都
  /// 确认」的既有行为一致，也对应云端 seed 的默认值。
  static String get exitDialogMode => rcString(_sub('startup', 'exitDialog')['mode'], 'always');

  /// 解析异常也返回 true：宁可保留「取消」，也不能把用户锁进只能退出的弹窗。
  static bool get exitDialogDismissible =>
      rcBool(_sub('startup', 'exitDialog')['dismissible'], true);

  /// 解析异常也返回 true：保持原有捐赠二维码区域可见，零影响。
  static bool get exitDialogShowDonate =>
      rcBool(_sub('startup', 'exitDialog')['showDonate'], true);

  static String get exitDialogTitle =>
      rcLocalized(_sub('startup', 'exitDialog')['titleI18n'], _locale);

  static String get exitDialogBody =>
      rcLocalized(_sub('startup', 'exitDialog')['bodyI18n'], _locale);

  /// 二维码图片地址（http(s)）。留空表示继续用 APK 内置的
  /// `assets/images/wechat.png`，换图不必再发版。
  static String get exitDialogQrImageUrl =>
      rcString(_sub('startup', 'exitDialog')['qrImageUrl'], '');

  /// 二维码下方标题，缺省回退本地 i18n 的「捐赠支持」。
  static String get exitDialogQrCaption =>
      rcLocalized(_sub('startup', 'exitDialog')['qrCaptionI18n'], _locale);

  /// 二维码下方的捐赠说明正文。
  static String get exitDialogDonateBody =>
      rcLocalized(_sub('startup', 'exitDialog')['donateBodyI18n'], _locale);

  /// 确定 / 取消按钮文案；留空回退本地 i18n。
  static String get exitDialogConfirmText =>
      rcLocalized(_sub('startup', 'exitDialog')['confirmTextI18n'], _locale);

  static String get exitDialogCancelText =>
      rcLocalized(_sub('startup', 'exitDialog')['cancelTextI18n'], _locale);

  static bool get shouldShowExitDialog {
    if (!exitDialogEnabled || exitDialogMode == 'never') return false;
    if (exitDialogMode == 'always') return true;
    return RemoteConfigStore.exitDialogShownRevision != (_current?.revision ?? 0);
  }

  static Future<void> markExitDialogShown() async {
    await RemoteConfigStore.setExitDialogShownRevision(_current?.revision ?? 0);
  }

  // ------------------------------------------------------------------
  // 更新策略（VersionUtil / HomeUpdateDialog 读取）
  // ------------------------------------------------------------------

  static bool get updateManaged => _section('update')['managed'] == true;

  static bool get updateAutoCheck =>
      updateManaged ? rcBool(_section('update')['autoCheck'], true) : true;

  static String get updatePrompt =>
      updateManaged ? rcString(_section('update')['prompt'], 'dialog') : 'dialog';

  static int get updateCheckIntervalHours =>
      updateManaged ? rcInt(_section('update')['checkIntervalHours'], 24) : 24;

  /// 完整的 version.json URL 列表；为空时沿用内置 GitHub 镜像。
  static List<String> get updateMirrorUrls =>
      updateManaged ? rcStringList(_section('update')['mirrorUrls']) : <String>[];

  /// 更新源：cloud / github / mirror / custom / upload。
  ///
  /// 老配置没有这个字段，按 cloud 处理 —— 行为与原来完全一致（终端只访问本域名）。
  /// 非法取值也回落 cloud，避免一个手抖的字符串把检查更新整条掐断。
  static String get updateSource {
    if (!updateManaged) return 'cloud';
    final value = rcString(_section('update')['source'], 'cloud').trim();
    return const <String>['cloud', 'github', 'mirror', 'custom', 'upload'].contains(value)
        ? value
        : 'cloud';
  }

  /// 自定义清单地址（custom / upload 用它；cloud 模式也可以覆盖默认端点）。
  static String get updateManifestUrl =>
      updateManaged ? rcString(_section('update')['manifestUrl'], '').trim() : '';

  /// GitHub 反代前缀（source=mirror 时拼在 GitHub 地址前面）。
  static String get updateMirrorPrefix {
    if (!updateManaged) return '';
    final value = rcString(_section('update')['mirrorPrefix'], '').trim();
    if (value.isEmpty || !value.startsWith('https://')) return '';
    return value.endsWith('/') ? value : '$value/';
  }

  /// 按 ABI 的安装包直链（留空 = 用清单里的 release 资产）。
  ///
  /// 填了就是「终端只认这个地址」：适合把 APK 放到自己的 CDN/网盘，彻底不依赖 GitHub。
  static Map<String, String> get updateDownloadUrls {
    if (!updateManaged) return const <String, String>{};
    final raw = _section('update')['downloads'];
    if (raw is! Map) return const <String, String>{};
    final result = <String, String>{};
    for (final abi in const <String>['arm64-v8a', 'armeabi-v7a']) {
      final value = rcString(raw[abi], '').trim();
      if (value.startsWith('http')) result[abi] = value;
    }
    return result;
  }

  static bool get updateAllowUserOverride =>
      updateManaged ? rcBool(_section('update')['allowUserOverride'], true) : true;

  static bool get updateAllowPrerelease =>
      updateManaged ? rcBool(_section('update')['allowPrerelease'], false) : false;

  static String get updateMinSupportedVersion =>
      updateManaged ? rcString(_section('update')['minSupportedVersion'], '') : '';

  /// 套餐指定的目标版本（云端「在线更新」板块选定的版本）。
  ///
  /// 非空表示「这台终端该升到这一版」：版本号、说明、按架构的直链都在配置里，
  /// 检查更新时不必再去问云端清单——按套餐分配固件就靠它。空串 = 没指定，
  /// 维持原来的「按更新源查清单」。
  static String get updateVersion =>
      updateManaged ? rcString(_section('update')['version'], '').trim() : '';

  /// 目标版本的扁平版本号（`3.0.43` → `130043`）；云端没给时由客户端推导。
  static int get updateVersionNum =>
      updateManaged ? rcInt(_section('update')['versionNum'], 0) : 0;

  /// 目标版本的更新说明；空串表示云端没写，终端只显示版本号。
  static String get updateVersionDesc =>
      updateManaged ? rcString(_section('update')['versionDesc'], '').trim() : '';

  static String get updateChangelog =>
      rcLocalized(_section('update')['changelogI18n'], _locale);

  static bool shouldCheckUpdateNow() {
    final hours = updateCheckIntervalHours;
    if (hours <= 0) return true;
    final last = RemoteConfigStore.lastUpdateCheckAt;
    if (last <= 0) return true;
    return DateTime.now().millisecondsSinceEpoch - last >= hours * 3600 * 1000;
  }

  static Future<void> markUpdateChecked() async {
    await RemoteConfigStore.setLastUpdateCheckAt(DateTime.now().millisecondsSinceEpoch);
  }
}

/// App 生命周期监听：回到前台（resumed）时静默拉取一次配置，让云端及时感知
/// 设备在线并下发最新文档，无需等到下一个 3 分钟心跳。
class _RemoteConfigLifecycleObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    try {
      unawaited(RemoteConfigService.syncNow());
    } catch (error) {
      debugPrint('[RemoteConfig] 前台恢复同步异常（已忽略）: $error');
    }
  }
}
