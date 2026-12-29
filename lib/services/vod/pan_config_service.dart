/// 网盘凭证的局域网配置入口。
///
/// 配置中心（TVBox 加固 jar 站点）里的扫码登录在部分盒子上会直接退出进程，
/// jar 内部是黑盒、拿不到源码；这里给手机/电脑网页一条直接写 jar prefs 的路，
/// 绕过电视上的扫码动作。键名必须与云端 `expandPan` 完全一致，否则就会出现
/// 「网页显示已配置、jar 仍报还没有配置 Cookie」那种自相矛盾的结果。
library;

import 'dart:convert';

import 'package:pure_live/services/remote_config/remote_config_store.dart';
import 'package:pure_live/services/vod/vod_spider_channel.dart';

class _Target {
  const _Target(this.file, this.entries);

  final String file;
  final List<Map<String, String>> entries;
}

class _Provider {
  const _Provider(this.id, this.label);

  final String id;
  final String label;
}

class PanConfigService {
  PanConfigService._();

  /// 加固 jar 真正读取的 prefs 文件（真机诊断确认）。
  static const String jarPrefsFile = 'NewWexFnw_preferences.xml';

  /// 网页表单里列出的网盘。顺序即展示顺序。
  static const List<_Provider> _providers = <_Provider>[
    _Provider('quark', '夸克网盘'),
    _Provider('uc', 'UC 网盘'),
    _Provider('baidu', '百度网盘'),
    _Provider('guazi', '瓜子网盘'),
  ];

  /// jar 内部代号与云端 provider id 不一致时在这里补别名。
  /// UC 在 prefs 里叫 `ucpan`，但日志标签是 `[uc][auth]`，两套都写。
  static const Map<String, List<String>> _jarIds = <String, List<String>>{
    'uc': <String>['ucpan', 'uc'],
  };

  static List<String> _idsOf(String provider) =>
      _jarIds[provider] ?? <String>[provider];

  /// 只认 jar 的网盘键，避免把设备的 device_key 等无关值带进配置草稿。
  static final RegExp _panKeyRe = RegExp(r'^(?:wex_[a-z0-9]+_cookie|pan_credential_[a-z0-9]+)$');

  /// 读取 jar 里此刻真实生效的网盘 Cookie。
  ///
  /// 电视端「配置中心扫码登录」是 jar 自己写 prefs，不经过我们；如果网页只读
  /// 本地云端快照，就会把刚扫码登录成功的账号显示成「未配置」，一保存还会用
  /// 旧快照覆盖掉它。存储扫描与 spider 同进程，读到的就是 jar 下一次要用的一份。
  /// 扫描失败时返回 null，调用方退回本地快照——网页配置本身不能因此打不开。
  static Future<List<Map<String, String>>?> _liveJarEntries() async {
    final scan = await VodSpiderChannel.storageScan(full: true);
    if (!scan.ok) return null;
    for (final file in scan.prefs) {
      if (file.name != jarPrefsFile) continue;
      return file.items
          .where((item) => _panKeyRe.hasMatch(item.key))
          .map((item) => <String, String>{'key': item.key, 'value': item.value})
          .toList(growable: false);
    }
    // prefs 文件还不存在（一次都没登录过）：本地快照里可能仍有云端下发值。
    return null;
  }

  /// 本地快照 + jar 实时值：同名键以 jar 为准，其余键保留。
  static Future<List<_Target>> _mergedTargets() async {
    final live = await _liveJarEntries();
    if (live == null || live.isEmpty) return _readTargets();
    return _mergeEntries(_readTargets(), live);
  }

  /// 纯函数版本的合并，供回归测试直接验证「电视扫码结果优先于旧快照」。
  static List<Map<String, dynamic>> mergeLiveEntries({
    required List<dynamic> storedTargets,
    required List<dynamic> liveEntries,
  }) {
    final live = liveEntries
        .whereType<Map>()
        .map((item) => <String, String>{
              'key': (item['key'] ?? '').toString(),
              'value': (item['value'] ?? '').toString(),
            })
        .where((entry) => entry['key']!.isNotEmpty)
        .toList(growable: false);
    return _mergeEntries(_decodeTargets(storedTargets), live)
        .map((target) => <String, dynamic>{
              'prefsFile': target.file,
              'entries': target.entries,
            })
        .toList(growable: false);
  }

  static List<_Target> _mergeEntries(
    List<_Target> stored,
    List<Map<String, String>> live,
  ) {
    // _readTargets 空配置返回的是 const 列表；这里一定会 add，先转可增长副本。
    final result = stored.toList(growable: true);
    if (live.isEmpty) return result;
    final index = result.indexWhere((target) => target.file == jarPrefsFile);
    final base = index >= 0 ? result[index].entries : const <Map<String, String>>[];
    final liveKeys = live.map((entry) => entry['key']).toSet();
    final merged = base.where((entry) => !liveKeys.contains(entry['key'])).toList()
      ..addAll(live);
    final target = _Target(jarPrefsFile, merged);
    if (index >= 0) {
      result[index] = target;
    } else {
      result.add(target);
    }
    return result;
  }

  /// 给网页看的列表：只回长度，不回 Cookie 本身（局域网也可能被同网段扫到）。
  static Future<List<Map<String, dynamic>>> list() async {
    final entries = <Map<String, String>>[];
    for (final target in await _mergedTargets()) {
      if (target.file == jarPrefsFile) entries.addAll(target.entries);
    }
    return _providers
        .map((provider) => <String, dynamic>{
              'id': provider.id,
              'name': provider.label,
              'configured': _cookieOf(entries, provider.id).isNotEmpty,
              'length': _cookieOf(entries, provider.id).length,
            })
        .toList(growable: false);
  }

  /// Read-only landing-zone map for the LAN management page.
  ///
  /// Shows which prefs file and keys the jar actually reads, plus whether a
  /// credential is present and its length — never the Cookie value itself.
  static Future<List<Map<String, dynamic>>> diagnostic() async {
    final entries = <Map<String, String>>[];
    for (final target in await _mergedTargets()) {
      if (target.file == jarPrefsFile) entries.addAll(target.entries);
    }
    return _providers
        .map((provider) {
          final cookie = _cookieOf(entries, provider.id);
          return <String, dynamic>{
            'id': provider.id,
            'name': provider.label,
            'file': jarPrefsFile,
            'keys': _idsOf(provider.id).map((id) => 'wex_${id}_cookie').toList(growable: false),
            'configured': cookie.isNotEmpty,
            'length': cookie.length,
            'note': provider.id == 'quark' ? '夸克凭证由加固 jar 自管，不从网页镜像写入' : '',
          };
        })
        .toList(growable: false);
  }

  /// 保存一个网盘的 Cookie；同时刷新本地缓存与 jar 的 SharedPreferences。
  ///
  /// 没有"只存本地等下次同步"的兜底：用户从网页点保存就是希望立刻能用，
  /// 写 jar 失败必须把错误传回网页，否则又是一次「显示成功但电视不认」。
  static Future<bool> save(String provider, String cookie) async {
    if (!_providers.any((item) => item.id == provider)) return false;
    final value = cookie.trim();
    if (value.isEmpty) return false;

    final targets = _withoutCookies(await _mergedTargets(), provider);
    final fresh = <Map<String, String>>[];
    for (final id in _idsOf(provider)) {
      fresh.add(<String, String>{'key': 'wex_${id}_cookie', 'value': value});
      fresh.add(<String, String>{
        'key': 'pan_credential_$id',
        'value': '{"a":"$id"}',
      });
    }
    final index = targets.indexWhere((target) => target.file == jarPrefsFile);
    if (index >= 0) {
      targets[index] = _Target(jarPrefsFile, <Map<String, String>>[
        ...targets[index].entries,
        ...fresh,
      ]);
    } else {
      targets.add(_Target(jarPrefsFile, fresh));
    }
    return _commit(targets);
  }

  /// 清空一个网盘：原生 applyPrefs 只能写不能删，用空串覆盖让 jar 的
  /// `auth()` 走「还没有配置」分支，比留着旧 Cookie 更安全。
  static Future<bool> clear(String provider) async {
    if (!_providers.any((item) => item.id == provider)) return false;
    final targets = _withoutCookies(await _mergedTargets(), provider);
    final cleared = <Map<String, String>>[];
    for (final id in _idsOf(provider)) {
      cleared.add(<String, String>{'key': 'wex_${id}_cookie', 'value': ''});
      cleared.add(<String, String>{'key': 'pan_credential_$id', 'value': ''});
    }
    final index = targets.indexWhere((target) => target.file == jarPrefsFile);
    if (index >= 0) {
      targets[index] = _Target(jarPrefsFile, <Map<String, String>>[
        ...targets[index].entries,
        ...cleared,
      ]);
    } else {
      targets.add(_Target(jarPrefsFile, cleared));
    }
    return _commit(targets);
  }

  static Future<bool> _commit(List<_Target> targets) async {
    await RemoteConfigStore.setPanCredentials(jsonEncode(<String, dynamic>{
      'managed': true,
      'targets': targets
          .map((target) => <String, dynamic>{
                'prefsFile': target.file,
                'entries': target.entries,
              })
          .toList(growable: false),
    }));
    final result = await VodSpiderChannel.applyPrefs(
      targets: targets
          .where((target) => target.entries.isNotEmpty)
          .map((target) => VodPrefsTarget(
                prefsFile: target.file,
                entries: target.entries
                    .map((entry) => VodPrefsEntry(
                          key: entry['key'] ?? '',
                          value: entry['value'] ?? '',
                        ))
                    .toList(growable: false),
              ))
          .toList(growable: false),
    );
    return result.ok;
  }

  static List<_Target> _withoutCookies(List<_Target> targets, String provider) {
    final ids = _idsOf(provider).toSet();
    bool isMine(String key) {
      for (final id in ids) {
        if (key == 'wex_${id}_cookie' || key == 'pan_credential_$id') return true;
      }
      return false;
    }

    return targets
        .map((target) => _Target(
              target.file,
              target.entries.where((entry) => !isMine(entry['key'] ?? '')).toList(),
            ))
        .toList(growable: true);
  }

  static String _cookieOf(List<Map<String, String>> entries, String provider) {
    for (final id in _idsOf(provider)) {
      for (final entry in entries) {
        if (entry['key'] == 'wex_${id}_cookie') return entry['value'] ?? '';
      }
    }
    return '';
  }

  static List<_Target> _readTargets() {
    final raw = RemoteConfigStore.panCredentials;
    if (raw.isEmpty) return const <_Target>[];
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return _decodeTargets((map['targets'] as List?) ?? const <dynamic>[]);
    } catch (_) {
      // 损坏的本地 JSON 不该让网页打不开：当空配置，用户重新填一次即可。
      return const <_Target>[];
    }
  }

  static List<_Target> _decodeTargets(List<dynamic> items) {
    final targets = <_Target>[];
    for (final item in items) {
      if (item is! Map) continue;
      final file = (item['prefsFile'] ?? '').toString().trim();
      if (file.isEmpty) continue;
      final rawEntries = (item['entries'] as List?) ?? const <dynamic>[];
      final entries = <Map<String, String>>[];
      for (final entry in rawEntries) {
        if (entry is! Map) continue;
        entries.add(<String, String>{
          'key': (entry['key'] ?? '').toString(),
          'value': (entry['value'] ?? '').toString(),
        });
      }
      targets.add(_Target(file, entries));
    }
    return targets;
  }
}
