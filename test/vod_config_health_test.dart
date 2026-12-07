/// 云端有效性检测结论在终端的优先级测试。
///
/// down 只影响默认站点的选择，不能把线路从配置里删掉：检测有滞后，
/// 运行时失败后浏览页仍会按原顺序逐个兜底。
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/vod_config.dart';

void main() {
  test('默认站点跳过被标记失效的线路与站点', () {
    final config = VodConfig.fromSection({
      'managed': true,
      'sources': <dynamic>[
        {'id': 's1', 'name': '线路1', 'health': 'down', 'failCount': 3},
        {'id': 's2', 'name': '线路2', 'health': 'ok', 'failCount': 0},
      ],
      'sites': <dynamic>[
        {'id': 's1:a', 'sourceId': 's1', 'name': 'A', 'api': 'https://a.example.com'},
        {'id': 's2:b', 'sourceId': 's2', 'name': 'B', 'api': 'https://b.example.com'},
        {'id': 's2:c', 'sourceId': 's2', 'name': 'C', 'api': 'https://c.example.com',
          'health': 'down'},
      ],
    });

    expect(config.preferredSite?.id, 's2:b');
    expect(config.usableSites.map((s) => s.id), ['s2:b']);
    expect(config.defaultSiteFor(config.sources.first)?.id, 's1:a');
  });

  test('全部标记失效时仍按原顺序兜底，老配置默认 unchecked', () {
    final config = VodConfig.fromSection({
      'sources': <dynamic>[
        {'id': 's1', 'name': '线路1', 'health': 'down'},
      ],
      'sites': <dynamic>[
        {'id': 's1:a', 'sourceId': 's1', 'name': 'A', 'api': 'https://a.example.com',
          'health': 'down'},
        {'id': 's1:b', 'sourceId': 's1', 'name': 'B', 'api': 'https://b.example.com'},
      ],
    });
    expect(config.usableSites, isEmpty);
    expect(config.preferredSite?.id, 's1:a');

    final legacy = VodConfig.fromSection({
      'sites': <dynamic>[
        {'id': 's1:a', 'sourceId': 's1', 'name': 'A', 'api': 'https://a.example.com'},
      ],
    });
    expect(legacy.sites.first.health, 'unchecked');
    expect(legacy.preferredSite?.id, 's1:a');
  });
}
