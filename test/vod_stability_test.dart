import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/vod_detail_cache.dart';
import 'package:pure_live/services/vod/vod_home_stability.dart';
import 'package:pure_live/services/vod/vod_models.dart';

/// 回归：借鉴 WBOX 的缓存/Flight/残缺识别思路后，SUTV 必须守住的行为。
///
/// 最怕的是「缓存写错」：换配置后还在显示旧站详情、正在看的片子被 LRU
/// 挤掉、并发请求各拉各的。这几条比缓存命中本身更值得锁死。
VodDetail _detail(String name) => VodDetail(id: 'id-$name', name: name);

VodHome _home({int categories = 3, bool items = true}) => VodHome(
      categories: List<VodCategory>.generate(
        categories,
        (i) => VodCategory(id: '$i', name: '分类$i'),
      ),
      items: items ? const [VodItem(id: '1', name: '片')] : const <VodItem>[],
    );

/// 模拟「进程重启」：新实例、空内存，但落盘存储还在。
class _MemoryHomeStore implements VodHomeStore {
  final Map<String, String> data = <String, String>{};

  @override
  String? read(String key) => data[key];

  @override
  void write(String key, String value) => data[key] = value;
}

void main() {
  Map<String, dynamic> load(String locale) =>
      jsonDecode(File('assets/translations/$locale.json').readAsStringSync())
          as Map<String, dynamic>;

  test('残缺与单线路的文案中英齐备', () {
    final zh = load('zh');
    final en = load('en');
    for (final key in <String>['vod_home_degraded', 'vod_single_line_failed']) {
      expect(zh[key], isA<String>(), reason: 'zh 缺 $key');
      expect(en[key], isA<String>(), reason: 'en 缺 $key');
    }
  });

  group('详情缓存', () {
    test('新鲜缓存不再打上游', () async {
      final cache = VodDetailCache.forTest();
      var calls = 0;
      Future<VodDetail> load() async {
        calls++;
        return _detail('a');
      }

      await cache.load('k', load);
      await cache.load('k', load);
      expect(calls, 1);
    });

    test('并发同键合并成一次请求', () async {
      final cache = VodDetailCache.forTest();
      final gate = Completer<VodDetail>();
      var calls = 0;
      Future<VodDetail> loader() async {
        calls++;
        return gate.future;
      }

      final first = cache.load('k', loader);
      final second = cache.load('k', loader);
      expect(calls, 1);
      gate.complete(_detail('a'));
      final results = await Future.wait([first, second]);
      expect(results.map((e) => e.name).toList(), ['a', 'a']);
    });

    test('LRU 淘汰最久未用，正在看的条目受保护', () async {
      final cache = VodDetailCache.forTest();
      await cache.load('watch', () async => _detail('watch'));
      cache.pin('watch');
      for (var i = 0; i < VodDetailCache.maxEntries + 2; i++) {
        await cache.load('k$i', () async => _detail('k$i'));
      }
      expect(cache.peek('watch'), isNotNull, reason: '正在看的片被 LRU 挤掉了');
      expect(cache.peek('k0'), isNull, reason: '最久未用的条目没有被淘汰');
    });

    test('过期宽限期内先交旧内容，后台刷新后写入新内容', () async {
      var now = DateTime(2026, 12, 1, 12);
      final cache = VodDetailCache.forTest(now: () => now);
      await cache.load('k', () async => _detail('old'));

      now = now.add(const Duration(hours: 2, minutes: 1));
      final refresh = Completer<VodDetail>();
      final stale = await cache.load('k', () => refresh.future);
      expect(stale.name, 'old', reason: '宽限期内应先给旧内容，不让用户干等');

      refresh.complete(_detail('new'));
      await refresh.future;
      await Future<void>.delayed(Duration.zero);
      expect(cache.peek('k')?.name, 'new');
    });

    test('配置刷新后，在途的旧请求不得写回缓存', () async {
      final cache = VodDetailCache.forTest();
      final gate = Completer<VodDetail>();
      final pending = cache.load('k', () => gate.future);
      cache.clear();
      gate.complete(_detail('old'));
      await pending;
      expect(cache.peek('k'), isNull);
    });
  });

  group('首页稳定性', () {
    setUp(() => VodHomeStability.instance.clear());

    test('分类在、列表空：只重试一次，不判残缺（配置中心形状）', () async {
      var calls = 0;
      final result = await VodHomeStability.instance.load('s1', () async {
        calls++;
        return _home(items: false);
      });
      // 上游可能只是偶发掐断，值得重放一次。
      expect(calls, 2);
      expect(result.isEmpty, false);
      // 配置中心的首页本来就没有内容，分类就是它的全部入口——
      // 这里若判残缺，电视上会挂一条红字把用户挡在分类外面。
      expect(VodHomeStability.instance.isDegraded('s1'), isFalse);
    });

    test('空首页判残缺，且不写基线', () async {
      var calls = 0;
      Future<VodHome> degraded() async {
        calls++;
        return _home(categories: 0, items: false);
      }

      await VodHomeStability.instance.load('s2', degraded);
      await VodHomeStability.instance.load('s2', degraded);
      // 每次残缺都会重试一次：2 次 load × 2 次请求。
      expect(calls, 4);
      expect(VodHomeStability.instance.isDegraded('s2'), isTrue);
    });

    test('正常结果的分类数成为基线，明显变少时判残缺', () async {
      await VodHomeStability.instance.load('s3', () async => _home(categories: 6));
      expect(VodHomeStability.instance.isDegraded('s3'), isFalse);

      await VodHomeStability.instance.load(
        's3',
        () async => _home(categories: 2),
      );
      expect(VodHomeStability.instance.isDegraded('s3'), isTrue);
    });

    test('并发同站合并成一次请求', () async {
      final gate = Completer<VodHome>();
      var calls = 0;
      Future<VodHome> fetch() async {
        calls++;
        return gate.future;
      }

      final first = VodHomeStability.instance.load('s4', fetch);
      final second = VodHomeStability.instance.load('s4', fetch);
      expect(calls, 1);
      gate.complete(_home());
      await Future.wait([first, second]);
    });

    test('冷启动后仍能从落盘缓存先铺首页', () async {
      var now = DateTime(2026, 12, 14, 10);
      final store = _MemoryHomeStore();
      final first = VodHomeStability.forTest(now: () => now, store: store);
      await first.load('cold', () async => _home());
      expect(store.data.isNotEmpty, isTrue, reason: '健康首页没有落盘');

      now = now.add(const Duration(hours: 1));
      final restarted = VodHomeStability.forTest(now: () => now, store: store);
      final cached = restarted.peek('cold');
      expect(cached, isNotNull, reason: '冷启动拿不到上次首页，又要从空屏转圈');
      expect(cached!.categories.length, 3);
      expect(restarted.peek('cold'), isNotNull, reason: '回填内存后应能重复读取');
    });

    test('落盘缓存过期后不再铺屏', () async {
      var now = DateTime(2026, 12, 14, 10);
      final store = _MemoryHomeStore();
      final first = VodHomeStability.forTest(now: () => now, store: store);
      await first.load('stale', () async => _home());

      now = now.add(const Duration(hours: 25));
      final restarted = VodHomeStability.forTest(now: () => now, store: store);
      expect(restarted.peek('stale'), isNull, reason: '过期首页不该继续铺屏');
    });

    test('残缺首页不落盘，冷启动不会铺空内容', () async {
      final store = _MemoryHomeStore();
      final first = VodHomeStability.forTest(store: store);
      await first.load('bad', () async => _home(categories: 0, items: false));
      expect(store.data.isEmpty, isTrue, reason: '残缺结果不该写进落盘缓存');
      final restarted = VodHomeStability.forTest(store: store);
      expect(restarted.peek('bad'), isNull);
    });
  });
}
