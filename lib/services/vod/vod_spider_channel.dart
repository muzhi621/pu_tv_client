import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// TVBox 爬虫（spider.jar）的 Android 宿主通道。
///
/// 与云端下发的站点配置配合使用：`api` 以 `csp_` 开头的站点，全部逻辑都在
/// 一个 dex jar 里，Android 侧用 DexClassLoader 加载后反射调用，Dart 侧只
/// 负责把方法名和参数递过去、把返回的原始 json 文本拿回来解析。
///
/// ## 为什么返回值不做异常抛
///
/// 这条链路的失败原因差异极大——jar 下不下来、类名对不对、宿主缺哪个依赖、
/// spider 自己抛了什么——在电视上用 toast 一个个试太慢。所以原生侧把失败
/// 归一成 `{ok:false, code, message, hint}`，这里原样带回给 UI，诊断页可以
/// 一次性把 code / hint / stack 都显示出来。
class VodSpiderChannel {
  VodSpiderChannel._();

  static const MethodChannel _channel = MethodChannel('pure_live/vod_spider');

  /// 非 Android 平台（含 `flutter test` 的宿主 VM）一律视为不支持，
  /// 上层据此隐藏影音板块的在线能力，而不是抛 MissingPluginException。
  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  /// 宿主环境自检：Android 版本、ABI、宿主依赖类是否齐全、已缓存 jar。
  static Future<VodHostDiagnostics> diagnostics() async {
    final raw = await _invokeMap('diagnostics');
    if (raw == null) {
      return const VodHostDiagnostics(ok: false, hostClassesMissing: <String>[]);
    }
    return VodHostDiagnostics(
      ok: raw['ok'] == true,
      androidSdk: _asInt(raw['androidSdk']),
      androidRelease: raw['androidRelease']?.toString(),
      abis: _asStringList(raw['abis']),
      hostClassesMissing: _asStringList(raw['hostClassesMissing']),
      runtimeClassesMissing: _asStringList(raw['runtimeClassesMissing']),
      optionalClassesMissing: _asStringList(raw['optionalClassesMissing']),
      quickJs: VodQuickJsStatus.fromMap(
        (raw['quickjs'] as Map?)?.cast<Object?, Object?>(),
      ),
      cachedJars: _asMapList(raw['cachedJars'])
          .map(
            (item) => VodCachedJar(
              name: item['name']?.toString() ?? '',
              bytes: _asInt(item['bytes']),
              readOnly: item['readOnly'] == true,
            ),
          )
          .toList(growable: false),
    );
  }

  /// 下载并解析 jar，列出可用爬虫类名。
  ///
  /// 这是接入新源的第一个动作：先确认 jar 能下、能解压、里面到底有哪些
  /// `com.github.catvod.spider.*`，再去和配置里的 `api` 对名字。
  static Future<VodJarInspection> inspectJar({
    required String url,
    bool force = false,
  }) async {
    final raw = await _invokeMap('inspectJar', <String, dynamic>{
      'url': url,
      'force': force,
    });
    if (raw == null || raw['ok'] != true) {
      return VodJarInspection.failed(_failureOf(raw));
    }
    return VodJarInspection(
      failure: null,
      jarPath: raw['jarPath']?.toString(),
      bytes: _asInt(raw['bytes']),
      readOnly: raw['readOnly'] == true,
      dexCount: _asInt(raw['dexCount']),
      bundlesBaseClass: raw['bundlesBaseClass'] == true,
      spiders: _asStringList(raw['spiders']),
    );
  }

  /// 只把 jar 落到本地缓存（预热用），**不解析**里面的类名。
  ///
  /// 与 [inspectJar] 的区别很实在：inspectJar 会把每个 `classes*.dex` 全读一遍
  /// 做类名扫描，几十 MB 的加固包在电视上要几百毫秒、还要白占内存。预热只需要
  /// 「文件在不在、md5 对不对」，所以单开一条轻量通道。
  ///
  /// [jarMd5] 必须带配置里声明的校验和：缓存判定要和 [prepareSite] 完全一致，
  /// 否则这里按「无 md5」下完，prepareSite 一比对不符又要重下一遍。
  static Future<VodJarWarmup> warmupJar({
    required String url,
    String jarMd5 = '',
  }) async {
    final raw = await _invokeMap('warmupJar', <String, dynamic>{
      'url': url,
      'jarMd5': jarMd5,
    });
    if (raw == null || raw['ok'] != true) {
      return VodJarWarmup.failed(_failureOf(raw));
    }
    return VodJarWarmup(
      bytes: _asInt(raw['bytes']),
      cached: raw['cached'] == true,
    );
  }

  /// 为一个站点建实例并完成 init。同一 `siteKey` 重复调用会复用已有实例，
  /// `force: true` 则销毁重建（换 ext 或 jar 更新后用）。
  ///
  /// [jarMd5] 是配置里 `url;md5;<hash>` 声明的校验和：宿主据此验证缓存
  /// jar 没被替换/过期，对不上会强制重下（见 #61）。
  static Future<VodSitePreparation> prepareSite({
    required String siteKey,
    required String jarUrl,
    required String api,
    String ext = '',
    String jarMd5 = '',
    bool force = false,
  }) async {
    final raw = await _invokeMap('prepareSite', <String, dynamic>{
      'siteKey': siteKey,
      'jarUrl': jarUrl,
      'api': api,
      'ext': ext,
      'jarMd5': jarMd5,
      'force': force,
    });
    if (raw == null || raw['ok'] != true) {
      return VodSitePreparation.failed(_failureOf(raw));
    }
    return VodSitePreparation(
      failure: null,
      siteKey: raw['siteKey']?.toString() ?? siteKey,
      api: raw['api']?.toString() ?? api,
      className: raw['className']?.toString(),
      jarPath: raw['jarPath']?.toString(),
      mode: raw['mode']?.toString(),
      initModes: _asStringList(raw['initModes']),
    );
  }

  /// 首页内容。`filter` 传 true 表示「顺便把筛选项定义带回来」。
  static Future<VodSpiderCall> homeContent({
    required String siteKey,
    bool filter = true,
  }) =>
      _call(siteKey, 'homeContent', <String, dynamic>{'filter': filter});

  static Future<VodSpiderCall> homeVideoContent({required String siteKey}) =>
      _call(siteKey, 'homeVideoContent');

  /// 分类列表。`extend` 是筛选参数，键值都按字符串传。
  static Future<VodSpiderCall> categoryContent({
    required String siteKey,
    required String tid,
    String pg = '1',
    bool filter = true,
    Map<String, String> extend = const <String, String>{},
  }) =>
      _call(siteKey, 'categoryContent', <String, dynamic>{
        'tid': tid,
        'pg': pg,
        'filter': filter,
        'extend': extend,
      });

  /// 详情。`ids` 一般是 `[vodId]`，个别 spider 会要 `["vodId", "1"]`。
  static Future<VodSpiderCall> detailContent({
    required String siteKey,
    required List<String> ids,
  }) =>
      _call(siteKey, 'detailContent', <String, dynamic>{'ids': ids});

  static Future<VodSpiderCall> searchContent({
    required String siteKey,
    required String key,
    bool quick = false,
    String? pg,
  }) =>
      _call(siteKey, 'searchContent', <String, dynamic>{
        'key': key,
        'quick': quick,
        if (pg != null && pg.isNotEmpty) 'pg': pg,
      });

  /// 播放直链。`flag` 是详情页里的线路名，`id` 是该线路的地址。
  static Future<VodSpiderCall> playerContent({
    required String siteKey,
    required String flag,
    required String id,
    List<String> vipFlags = const <String>[],
  }) =>
      _call(siteKey, 'playerContent', <String, dynamic>{
        'flag': flag,
        'id': id,
        'vipFlags': vipFlags,
      });

  static Future<VodSpiderCall> action({
    required String siteKey,
    required String action,
  }) =>
      _call(siteKey, 'action', <String, dynamic>{'action': action});

  /// 宿主存储扫描：spider 与我们同进程，它写的 Cookie/配置都在本应用数据目录。
  ///
  /// 加固 jar 的键名静态读不出来，但存储是明文的——这一步是确定「Cookie 存在
  /// 哪个 prefs 键」最快的办法。值只回显前 12 个字符，凭证明文不进日志。
  static Future<VodStorageScan> storageScan({bool full = false}) async {
    final raw = await _invokeMap('storageScan', <String, dynamic>{'full': full});
    if (raw == null || raw['ok'] != true) {
      return VodStorageScan(failure: _failureOf(raw));
    }
    final prefs = _asMapList(raw['prefs'])
        .map(
          (file) => VodStorageFile(
            name: file['file']?.toString() ?? '',
            bytes: _asInt(file['bytes']),
            items: _asMapList(file['items'])
                .map(
                  (item) => VodStorageEntry(
                    key: item['key']?.toString() ?? '',
                    type: item['type']?.toString() ?? '',
                    length: _asInt(item['length']),
                    preview: item['preview']?.toString() ?? '',
                    // 老版本不返回该字段：按「以前一律截 12 字」兼容成 true，
                    // 免得升级后旧壳的数据被当成完整值展示。
                    truncated: item['truncated'] != false,
                    value: item['value']?.toString() ?? '',
                  ),
                )
                .toList(growable: false),
          ),
        )
        .toList(growable: false);
    final files = _asMapList(raw['files'])
        .map(
          (item) => VodStorageFile(
            name: item['name']?.toString() ?? '',
            bytes: _asInt(item['bytes']),
            items: const <VodStorageEntry>[],
          ),
        )
        .toList(growable: false);
    return VodStorageScan(prefs: prefs, files: files);
  }

  /// 把云端下发的网盘凭证写回 jar 的 SharedPreferences。
  ///
  /// jar 的登录态存在它自己命名的 prefs 文件里（实测 `NewWxovFw_preferences.xml`
  /// 的 `wx_quark_cookie`），既不读 `ext` 也不写 WebView CookieStore。宿主与 jar
  /// 同进程同 UID，用同名 SharedPreferences 打开就是同一个实例，写完 jar 下一次
  /// 读取即可见 —— 所以「云端配一次、终端不用扫码」只需要这一步。
  ///
  /// 调用点固定在 `prepareSite` 之前：jar 可能在 init 时把 Cookie 抄进内存字段。
  ///
  /// v3.0.68 起支持多目标：云端把账号展开成 `targets`（每个 prefs 文件一组），
  /// 夸克与百度可以同时下发。老的 `prefsFile` + `entries` 仍可用作单目标调用。
  static Future<VodPrefsWrite> applyPrefs({
    String prefsFile = '',
    List<VodPrefsEntry> entries = const <VodPrefsEntry>[],
    List<VodPrefsTarget> targets = const <VodPrefsTarget>[],
  }) async {
    final resolved = <VodPrefsTarget>[
      ...targets.where((target) =>
          target.prefsFile.trim().isNotEmpty && target.entries.isNotEmpty),
      if (prefsFile.trim().isNotEmpty && entries.isNotEmpty)
        VodPrefsTarget(prefsFile: prefsFile, entries: entries),
    ];
    if (resolved.isEmpty) return const VodPrefsWrite(written: 0);
    final raw = await _invokeMap('applyPrefs', <String, dynamic>{
      'targets': resolved
          .map((target) => <String, dynamic>{
                'prefsFile': target.prefsFile.trim(),
                'entries': target.entries
                    .map((entry) => <String, String>{
                          'key': entry.key,
                          'value': entry.value,
                        })
                    .toList(growable: false),
              })
          .toList(growable: false),
    });
    if (raw == null || raw['ok'] != true) {
      return VodPrefsWrite(written: 0, failure: _failureOf(raw));
    }
    return VodPrefsWrite(
      written: _asInt(raw['written']),
      failure: raw['partial'] == true
          ? VodSpiderFailure(
              code: 'prefs_partial',
              message: (raw['message'] ?? '部分 prefs 文件写入失败').toString(),
            )
          : null,
    );
  }

  /// 释放实例。不传 `siteKey` 表示全量释放（切源、退出影音板块时用）。
  static Future<void> releaseSite({String? siteKey}) async {
    await _invokeMap('releaseSite', <String, dynamic>{'siteKey': siteKey ?? ''});
  }

  /// 清空 jar 与 dex 缓存；换源或调试加载失败时用。
  static Future<int> clearCache() async {
    final raw = await _invokeMap('clearCache');
    return _asInt(raw?['removed']);
  }

  /// 读取崩溃取证：最后一次 jar 调用 + 最近的崩溃堆栈。
  ///
  /// 加固 jar 在扫码登录路径上崩溃时，进程会直接消失，系统日志在电视上
  /// 根本拿不到。原生侧因此常驻一份「最后动作 + 异常堆栈」，这里只是把它
  /// 读上来给诊断页显示。
  static Future<VodCrashReport> crashLog() async {
    final raw = await _invokeMap('crashLog');
    if (raw == null || raw['ok'] != true) {
      return const VodCrashReport(lastStage: '', crash: '');
    }
    return VodCrashReport(
      lastStage: raw['lastStage']?.toString() ?? '',
      crash: raw['crash']?.toString() ?? '',
    );
  }

  // ------------------------------------------------------------------------

  static Future<VodSpiderCall> _call(
    String siteKey,
    String method, [
    Map<String, dynamic> args = const <String, dynamic>{},
  ]) async {
    final raw = await _invokeMap('invoke', <String, dynamic>{
      'siteKey': siteKey,
      'method': method,
      ...args,
    });
    if (raw == null || raw['ok'] != true) {
      return VodSpiderCall(
        ok: false,
        value: null,
        boolValue: null,
        elapsedMs: _asInt(raw?['elapsedMs']),
        failure: _failureOf(raw),
      );
    }
    return VodSpiderCall(
      ok: true,
      value: raw['value']?.toString(),
      boolValue: raw['boolValue'] is bool ? raw['boolValue'] as bool : null,
      elapsedMs: _asInt(raw['elapsedMs']),
      failure: null,
    );
  }

  /// 通道本身不可用时（非 Android、通道未注册）也要给一份结构化失败，
  /// 否则调用方得同时处理 null 和异常两种缺省。
  static Future<Map<String, dynamic>?> _invokeMap(
    String method, [
    Map<String, dynamic>? args,
  ]) async {
    if (!isSupported) {
      return <String, dynamic>{
        'ok': false,
        'code': 'unsupported_platform',
        'message': '当前平台不支持 TVBox 爬虫宿主（仅 Android）。',
      };
    }
    try {
      return await _channel.invokeMapMethod<String, dynamic>(method, args);
    } on MissingPluginException catch (error) {
      return <String, dynamic>{
        'ok': false,
        'code': 'channel_missing',
        'message': '原生桥接未注册：${error.message ?? 'pure_live/vod_spider'}',
        'hint': '确认安装的是 v3.0.15 及之后的 APK。',
      };
    } on PlatformException catch (error) {
      return <String, dynamic>{
        'ok': false,
        'code': error.code,
        'message': error.message ?? '原生调用失败',
        'exception': error.details?.toString(),
      };
    }
  }

  static VodSpiderFailure? _failureOf(Map<String, dynamic>? raw) {
    if (raw == null) {
      return const VodSpiderFailure(
        code: 'no_response',
        message: '原生侧没有返回任何内容。',
      );
    }
    if (raw['ok'] == true) return null;
    return VodSpiderFailure(
      code: raw['code']?.toString() ?? 'unknown',
      message: raw['message']?.toString() ?? '未知错误',
      hint: raw['hint']?.toString(),
      exception: raw['exception']?.toString(),
      stack: raw['stack']?.toString(),
    );
  }

  static int _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  static List<String> _asStringList(Object? value) {
    if (value is! List) return const <String>[];
    return value.map((item) => item?.toString() ?? '').toList(growable: false);
  }

  static List<Map<dynamic, dynamic>> _asMapList(Object? value) {
    if (value is! List) return const <Map<dynamic, dynamic>>[];
    return value.whereType<Map<dynamic, dynamic>>().toList(growable: false);
  }
}

/// 待写入 jar prefs 的一个键值对（来自云端 `sections.pan.entries`）。
class VodPrefsEntry {
  const VodPrefsEntry({required this.key, required this.value});

  final String key;
  final String value;
}

/// 一个 prefs 文件的完整写入目标（来自云端 `sections.pan.targets`）。
///
/// 不同网盘的登录态落在不同文件里（夸克 `NewWxovFw_preferences.xml`、
/// 百度 `com.mystyle.sutv.tv_preferences.xml`），所以一次同步可能要写多个文件。
class VodPrefsTarget {
  const VodPrefsTarget({required this.prefsFile, required this.entries});

  final String prefsFile;
  final List<VodPrefsEntry> entries;
}

/// 网盘凭证写入结果。`written` 是真正落盘的键数（非法键会被原生侧跳过）。
class VodPrefsWrite {
  const VodPrefsWrite({required this.written, this.failure});

  final int written;
  final VodSpiderFailure? failure;

  bool get ok => failure == null;
}

class VodSpiderFailure {
  const VodSpiderFailure({
    required this.code,
    required this.message,
    this.hint,
    this.exception,
    this.stack,
  });

  final String code;
  final String message;
  final String? hint;
  final String? exception;
  final String? stack;

  /// 给界面用的一行摘要：错误码 + 人话 + 修复建议。
  String get summary {
    final buffer = StringBuffer('[$code] $message');
    if (hint != null && hint!.isNotEmpty) buffer.write('\n$hint');
    return buffer.toString();
  }

  @override
  String toString() => summary;
}

/// 宿主存储扫描结果：shared_prefs 各文件的键值形状 + files 目录清单。
class VodStorageScan {
  const VodStorageScan({
    this.failure,
    this.prefs = const <VodStorageFile>[],
    this.files = const <VodStorageFile>[],
  });

  final VodSpiderFailure? failure;

  /// `shared_prefs/*.xml` 逐个展开的键。
  final List<VodStorageFile> prefs;

  /// 应用私有 files 目录顶层清单（含 jar 缓存目录名）。
  final List<VodStorageFile> files;

  bool get ok => failure == null;
}

class VodStorageFile {
  const VodStorageFile({
    required this.name,
    required this.bytes,
    required this.items,
  });

  final String name;
  final int bytes;
  final List<VodStorageEntry> items;
}

class VodStorageEntry {
  const VodStorageEntry({
    required this.key,
    required this.type,
    required this.length,
    required this.preview,
    this.truncated = true,
    this.value = '',
  });

  final String key;
  final String type;
  final int length;

  /// 值得回显的部分：凭证类只有**前 12 个字符**（认出是 Cookie 就够），
  /// 普通状态标记给完整值（`pan_credential_*` 这种 15 字标记被截一半，
  /// 就没法判断 jar 认哪个网盘已登录）。
  final String preview;

  /// `preview` 是否被截断。false 时界面不该补省略号——补了会让人以为还有内容。
  final bool truncated;

  /// 完整值。只有导出模式（`storageScan(full: true)`）才有内容，
  /// 常规扫描留空——凭证不该出现在日常日志与截图里。
  final String value;
}

class VodCachedJar {
  const VodCachedJar({
    required this.name,
    required this.bytes,
    required this.readOnly,
  });

  final String name;
  final int bytes;
  final bool readOnly;
}

/// 预热结果：jar 是否已在本地、多大、这次有没有走网络。
class VodJarWarmup {
  const VodJarWarmup({this.failure, this.bytes = 0, this.cached = false});

  factory VodJarWarmup.failed(VodSpiderFailure? failure) => VodJarWarmup(
        failure: failure ??
            const VodSpiderFailure(code: 'unknown', message: 'jar 预热失败'),
      );

  final VodSpiderFailure? failure;
  final int bytes;

  /// true 表示命中本地缓存，这次没有下载。
  final bool cached;

  bool get ok => failure == null;
}

/// 崩溃取证：最后一次 jar 动作 + 最近的崩溃堆栈。
///
/// [crash] 为空是正常情况（还没崩过）。非空时第一行带
/// `thread=… fromJar=…`：`fromJar=true` 说明是 spider jar 自己的代码抛的，
/// 而不是我们的宿主桥。
class VodCrashReport {
  const VodCrashReport({required this.lastStage, required this.crash});

  /// 形如 `1733... invoke detailContent @config_center done`。
  final String lastStage;

  /// 最近一次的异常堆栈（最多几 KB）；空串表示没记录到。
  final String crash;

  bool get hasCrash => crash.trim().isNotEmpty;
}

class VodHostDiagnostics {
  const VodHostDiagnostics({
    required this.ok,
    required this.hostClassesMissing,
    this.androidSdk = 0,
    this.androidRelease,
    this.abis = const <String>[],
    this.cachedJars = const <VodCachedJar>[],
    this.runtimeClassesMissing = const <String>[],
    this.optionalClassesMissing = const <String>[],
    this.quickJs = const VodQuickJsStatus(),
  });

  final bool ok;
  final int androidSdk;
  final String? androidRelease;
  final List<String> abis;

  /// 基础契约类缺失：会导致 csp_ 链路整体不可用。
  final List<String> hostClassesMissing;

  /// 由宿主源码提供的运行时实现类缺失（OkHttp / OkDns / Auth / logger 等）。
  /// 缺了同样致命 —— spider 一调 safeDns 或 Decoder 就 NoClassDefFoundError，
  /// 因此与 [hostClassesMissing] 一起计入 [ok]。
  final List<String> runtimeClassesMissing;

  /// 可选能力缺失，例如尚未内置的 Python / Node.js 运行时。不参与 [ok] 判定。
  final List<String> optionalClassesMissing;

  /// QuickJS 是否真的可用（#63）。看类是否存在没用，必须真求值一次。
  final VodQuickJsStatus quickJs;

  final List<VodCachedJar> cachedJars;
}

/// QuickJS 运行时状态。
///
/// [installed] 表示当前 ABI 的 `libquickjs-wrapper.so` 已随 APK 解压到
/// nativeLibraryDir；[checked] 表示宿主真的跑通了一次 `6 * 7`。
/// 两者都为真才算 JS 引擎可用 —— 只看类存在会被「.so 漏打进某个 ABI」骗过去。
class VodQuickJsStatus {
  const VodQuickJsStatus({
    this.installed = false,
    this.checked = false,
    this.error,
    this.compatibilityId,
  });

  factory VodQuickJsStatus.fromMap(Map<Object?, Object?>? raw) {
    if (raw == null) return const VodQuickJsStatus();
    return VodQuickJsStatus(
      installed: raw['installed'] == true,
      checked: raw['checked'] == true,
      error: raw['error']?.toString(),
      compatibilityId: raw['compatibilityId']?.toString(),
    );
  }

  final bool installed;
  final bool checked;
  final String? error;
  final String? compatibilityId;

  bool get available => installed && checked;
}

class VodJarInspection {
  const VodJarInspection({
    required this.failure,
    this.jarPath,
    this.bytes = 0,
    this.readOnly = false,
    this.dexCount = 0,
    this.bundlesBaseClass = false,
    this.spiders = const <String>[],
  });

  factory VodJarInspection.failed(VodSpiderFailure? failure) =>
      VodJarInspection(
        failure: failure ??
            const VodSpiderFailure(code: 'unknown', message: 'jar 解析失败'),
      );

  final VodSpiderFailure? failure;
  final String? jarPath;
  final int bytes;
  final bool readOnly;
  final int dexCount;

  /// jar 是否自带 `com.github.catvod.crawler.Spider`。
  /// 为 false 是正常情况（依赖宿主提供），为 true 说明是自包含 jar。
  final bool bundlesBaseClass;

  /// 可直接填进站点 `api` 字段的短类名（已去掉包路径）。
  final List<String> spiders;

  bool get ok => failure == null;
}

class VodSitePreparation {
  const VodSitePreparation({
    required this.failure,
    this.siteKey = '',
    this.api = '',
    this.className,
    this.jarPath,
    this.mode,
    this.initModes = const <String>[],
  });

  factory VodSitePreparation.failed(VodSpiderFailure? failure) =>
      VodSitePreparation(
        failure: failure ??
            const VodSpiderFailure(code: 'unknown', message: '站点准备失败'),
      );

  final VodSpiderFailure? failure;
  final String siteKey;
  final String api;
  final String? className;
  final String? jarPath;

  /// `created` 或 `reused`。
  final String? mode;

  /// 实际调用了哪些 init 重载，用于排查「初始化静默不生效」。
  final List<String> initModes;

  bool get ok => failure == null;
}

class VodSpiderCall {
  const VodSpiderCall({
    required this.ok,
    required this.value,
    required this.boolValue,
    required this.elapsedMs,
    required this.failure,
  });

  final bool ok;

  /// spider 返回的原始 json 文本，未做任何改写。
  final String? value;
  final bool? boolValue;
  final int elapsedMs;
  final VodSpiderFailure? failure;

  /// 把 `value` 按 json 对象解析；解析不了返回 null（部分站点返回数组）。
  Map<String, dynamic>? get jsonObject {
    final text = value?.trim();
    if (text == null || text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return decoded.map((key, value) => MapEntry(key.toString(), value));
    } on FormatException {
      return null;
    }
    return null;
  }

  /// 解析成列表，兼容 `{list: [...]}` 与直接数组两种返回。
  List<Map<String, dynamic>> jsonList([String key = 'list']) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return const <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(text);
      final rawList = switch (decoded) {
        List<dynamic> list => list,
        Map<dynamic, dynamic> map when map[key] is List => map[key] as List<dynamic>,
        _ => const <dynamic>[],
      };
      return rawList
          .whereType<Map<dynamic, dynamic>>()
          .map((item) => item.map((k, v) => MapEntry(k.toString(), v)))
          .toList(growable: false);
    } on FormatException {
      return const <Map<String, dynamic>>[];
    }
  }
}
