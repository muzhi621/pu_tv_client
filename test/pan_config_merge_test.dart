/// 网盘凭证双保险回归测试。
///
/// 根因：电视端「配置中心」扫码登录是 jar 自己写 SharedPreferences，不经过
/// 我们的云端快照。网页配置若只读快照，就会把刚扫码登录的账号显示成未配置，
/// 保存时还会用旧 Cookie 覆盖它。这里验证 jar 实时值优先于旧快照。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/pan_config_service.dart';

Map<String, dynamic> _target(String file, Map<String, String> entries) =>
    <String, dynamic>{
      'prefsFile': file,
      'entries': entries.entries
          .map((e) => <String, dynamic>{'key': e.key, 'value': e.value})
          .toList(growable: false),
    };

Map<String, String> _entries(List<dynamic> targets, String file) {
  for (final target in targets) {
    final map = target as Map<String, dynamic>;
    if (map['prefsFile'] != file) continue;
    return <String, String>{
      for (final entry in (map['entries'] as List<dynamic>))
        (entry as Map<String, dynamic>)['key'] as String:
            (entry as Map<String, dynamic>)['value'] as String,
    };
  }
  return <String, String>{};
}

void main() {
  test('电视扫码写入的 Cookie 优先于本地旧快照', () {
    final merged = PanConfigService.mergeLiveEntries(
      storedTargets: <dynamic>[
        _target(PanConfigService.jarPrefsFile, <String, String>{
          'wex_quark_cookie': 'old-quark',
          'wex_guazi_cookie': 'keep-me',
        }),
        _target('NewWxovFw_preferences.xml', <String, String>{
          'wx_baidu_cookie': 'keep-other-file',
        }),
      ],
      liveEntries: <dynamic>[
        <String, dynamic>{'key': 'wex_quark_cookie', 'value': 'tv-scan-quark'},
        <String, dynamic>{'key': 'wex_ucpan_cookie', 'value': 'tv-scan-uc'},
      ],
    );

    final jar = _entries(merged, PanConfigService.jarPrefsFile);
    expect(jar['wex_quark_cookie'], 'tv-scan-quark');
    expect(jar['wex_ucpan_cookie'], 'tv-scan-uc');
    // 无关的 jar 键与另一个 prefs 文件不能被合并过程丢掉。
    expect(jar['wex_guazi_cookie'], 'keep-me');
    expect(
      _entries(merged, 'NewWxovFw_preferences.xml')['wx_baidu_cookie'],
      'keep-other-file',
    );
  });

  test('jar 还没有网盘键时保留云端快照', () {
    final stored = <dynamic>[
      _target(PanConfigService.jarPrefsFile, <String, String>{
        'wex_baidu_cookie': 'cloud-baidu',
      }),
    ];
    final merged = PanConfigService.mergeLiveEntries(
      storedTargets: stored,
      liveEntries: const <dynamic>[],
    );
    expect(
      _entries(merged, PanConfigService.jarPrefsFile)['wex_baidu_cookie'],
      'cloud-baidu',
    );
  });

  test('中英文翻译都含电视扫码双保险文案', () {
    for (final lang in <String>['zh', 'en']) {
      final raw = File('assets/translations/$lang.json').readAsStringSync();
      final map = jsonDecode(raw) as Map<String, dynamic>;
      for (final key in <String>[
        'vod_tv_scan_login',
        'vod_tv_scan_hint',
        'vod_tv_scan_pick_title',
        'vod_tv_scan_no_site',
      ]) {
        expect(map[key], isNotEmpty, reason: '$lang 缺少 $key');
      }
    }
  });
}
