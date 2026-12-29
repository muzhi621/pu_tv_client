/// 站点成功率本地学习排序：默认严格保序，开启后按权重排序且不删记录。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/vod_config.dart';
import 'package:pure_live/services/vod/vod_site_stats_store.dart';

VodConfig _config({String defaultSiteId = ''}) => VodConfig.fromSection({
      'managed': true,
      'defaultSiteId': defaultSiteId,
      'sources': <dynamic>[
        {'id': 'v1', 'name': 'Line', 'health': 'ok'},
      ],
      'sites': <dynamic>[
        {'id': 's1', 'sourceId': 'v1', 'name': 'One', 'api': 'https://a'},
        {'id': 's2', 'sourceId': 'v1', 'name': 'Two', 'api': 'https://b'},
        {'id': 's3', 'sourceId': 'v1', 'name': 'Three', 'api': 'https://c', 'health': 'down'},
      ],
    });

Map<String, VodSiteLocalStats> _stats(int now) => <String, VodSiteLocalStats>{
      's1': VodSiteLocalStats(ok: 0, fail: 5, lastOkAt: 0, lastFailAt: now),
      's2': VodSiteLocalStats(ok: 4, fail: 0, lastOkAt: now, lastFailAt: 0),
    };

void main() {
  test('默认关闭时严格保持配置顺序', () async {
    final config = _config();
    final now = DateTime.now().millisecondsSinceEpoch;
    final sync = config.applyLocalOrderSync(_stats(now), false);
    final async = await config.applyLocalHealth(_stats(now), false);
    expect(sync.sites.map((s) => s.id), ['s1', 's2', 's3']);
    expect(async.sites.map((s) => s.id), ['s1', 's2', 's3']);
    expect(config.healthSortEnabled, isFalse);
  });

  test('开启后成功站点优先、失败站点降权，down 只降权不删', () async {
    final config = _config();
    final now = DateTime.now().millisecondsSinceEpoch;
    final sync = config.applyLocalOrderSync(_stats(now), true);
    final async = await config.applyLocalHealth(_stats(now), true);
    expect(sync.sites.map((s) => s.id), ['s2', 's1', 's3']);
    expect(async.sites.map((s) => s.id), ['s2', 's1', 's3']);
    expect(sync.healthSortEnabled, isTrue);
  });

  test('云端 defaultSiteId 始终优先于本地统计', () {
    final config = _config(defaultSiteId: 's1');
    final ranked = config.applyLocalOrderSync(_stats(DateTime.now().millisecondsSinceEpoch), true);
    expect(ranked.sites.map((s) => s.id), ['s2', 's1', 's3']);
    expect(ranked.preferredSite?.id, 's1');
  });
}
