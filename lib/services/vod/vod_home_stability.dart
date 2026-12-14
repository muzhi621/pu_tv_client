/// 首页（分类 + 推荐）结果的稳定性守护。
///
/// 对应 WBOX v3.0.58 修的那类问题：上游偶发返回残缺结果，客户端当成正常
/// 数据铺开，用户只看到「这个分类下没有内容」。这里做四件事：
///  1. 同站并发合并（Flight），切分类连点时不会多线程抢同一份数据；
///  2. 残缺结果**重试一次**，且绝不拿它更新「这个站正常有多少分类」的基线；
///  3. 重试后仍残缺时返回原样（内容照常显示），但打上 degraded 标记，
///     UI 才能给出比「暂无内容」更准确的提示。
///  4. 上一次成功结果落盘，冷启动/配置刷新后也能先铺内容再静默刷新。
///
/// 基线是每个站自己的历史水平，不写死数字 —— 只有 2 个分类的站点不该被
/// 误判成异常。
library;

import 'dart:async';
import 'dart:convert';

import 'package:pure_live/core/utils/hive_pref_util.dart';

import 'vod_models.dart';

/// 首页缓存的持久化后端。
///
/// 抽成接口是为了让测试能模拟「进程重启」：新实例、空内存，但存储还在。
abstract class VodHomeStore {
  const VodHomeStore();

  String? read(String key);

  void write(String key, String value);
}

class _HiveHomeStore extends VodHomeStore {
  const _HiveHomeStore();

  @override
  String? read(String key) {
    // 启动早期 Hive 还没打开时读取要静默失败，绝不能因为缓存把首页打挂。
    if (!HivePrefUtil.isInitialized) return null;
    return HivePrefUtil.getString(key);
  }

  @override
  void write(String key, String value) {
    if (!HivePrefUtil.isInitialized) return;
    // 同一次会话里已经铺好内容，落盘失败不影响用户当前看到的东西。
    unawaited(HivePrefUtil.setString(key, value));
  }
}

class VodHomeStability {
  VodHomeStability._({DateTime Function()? now, VodHomeStore? store})
      : _now = now ?? DateTime.now,
        _store = store ?? const _HiveHomeStore();

  /// 测试专用：注入内存存储与可控时钟，验证冷启动先铺旧内容、过期不再给。
  factory VodHomeStability.forTest({
    DateTime Function()? now,
    VodHomeStore? store,
  }) =>
      VodHomeStability._(now: now, store: store);

  static final VodHomeStability instance = VodHomeStability._();

  /// 持久化 key 前缀：避免与 app_settings 里其它字符串撞名。
  static const String _persistPrefix = 'vod_home_cache_';

  /// 超过这个时长不再拿旧首页铺屏：影视站点的推荐会变，太旧的缓存
  /// 会让用户一进来就看到下架内容。后台刷新成功会立即覆盖它。
  static const Duration _persistTtl = Duration(hours: 24);

  final VodHomeStore _store;
  final DateTime Function() _now;

  final Map<String, int> _baseline = <String, int>{};
  final Set<String> _degraded = <String>{};
  final Map<String, Future<VodHome>> _flights = <String, Future<VodHome>>{};

  /// 上一次成功拿到的首页，按 `engine.cacheKey(site)` 存。
  ///
  /// 内存命中优先；没有才读落盘副本，并把结果回填内存避免反复解码。
  final Map<String, VodHome> _lastHome = <String, VodHome>{};

  int _generation = 0;

  /// 取上一次成功的首页；没有或已过期则返回 null。
  ///
  /// 调用方拿到后应当**先铺内容再刷新**：电视上白屏转圈五秒和「内容立刻
  /// 出现、几秒后悄悄更新」是两种完全不同的产品。
  VodHome? peek(String key) {
    final memory = _lastHome[key];
    if (memory != null) return memory;
    final raw = _store.read(_persistPrefix + key);
    if (raw == null) return null;
    final restored = _decode(raw);
    if (restored == null || restored.isEmpty) return null;
    _lastHome[key] = restored;
    return restored;
  }

  /// 取首页。同一 key 的并发请求共用同一个 Future。
  Future<VodHome> load(String key, Future<VodHome> Function() fetch) {
    final flying = _flights[key];
    if (flying != null) return flying;

    final completer = Completer<VodHome>();
    _flights[key] = completer.future;
    unawaited(completer.future.then<void>((_) {}, onError: (Object _, StackTrace __) {}));
    unawaited(_run(key, fetch, completer, _generation));
    return completer.future;
  }

  Future<void> _run(
    String key,
    Future<VodHome> Function() fetch,
    Completer<VodHome> completer,
    int generation,
  ) async {
    try {
      var result = await fetch();
      // 「分类在、首页空」既可能是网关型 spider 的偶发残缺，也可能是配置中心
      // 这类**本来就没有首页内容**的站点（分类就是它的全部入口）。所以只重试
      // 一次，但不算残缺——否则电视上会一直挂一条「上游返回不完整」的红字，
      // 把用户挡在真正可点的分类外面。
      if (_needsRetry(result)) {
        // 第二次是同一个接口的原样重放：上游的偶发残缺（未知耗时、并发掐断）
        // 往往一次就能自愈。不做无限重试，慢源最多等两倍时间。
        result = await fetch();
      }
      final degraded = _looksDegraded(result, _baseline[key]);

      if (generation == _generation) {
        if (degraded) {
          _degraded.add(key);
          // 关键：残缺结果不落基线，也不落盘。否则一次冷启动的残缺会把
          // 「正常水平」永久拉低，下次进来还会拿空首页铺满屏幕。
        } else {
          _baseline[key] = result.categories.length;
          // 只有健康结果才覆盖缓存：残缺首页一旦铺到屏幕上，用户会以为
          // 这个站没内容，比多转一圈更糟。
          _lastHome[key] = result;
          _degraded.remove(key);
          _store.write(_persistPrefix + key, _encode(result));
        }
      }
      if (!completer.isCompleted) completer.complete(result);
    } catch (error, stack) {
      if (!completer.isCompleted) completer.completeError(error, stack);
    } finally {
      if (identical(_flights[key], completer.future)) _flights.remove(key);
    }
  }

  /// 值得再试一次的形状：完全没有内容，或者分类在但一条都没有。
  bool _needsRetry(VodHome home) =>
      home.isEmpty || (home.categories.isNotEmpty && home.items.isEmpty);

  bool _looksDegraded(VodHome home, int? baseline) {
    if (home.isEmpty) return true;
    if (baseline != null && baseline >= 3 && home.categories.length * 2 < baseline) {
      return true;
    }
    return false;
  }

  /// 上一次 load 的结果是否仍被判为残缺。只在 load 完成后读。
  bool isDegraded(String key) => _degraded.contains(key);

  /// 配置刷新后丢弃内存基线与内存首页：不同源的站点 id 可能复用，旧基线
  /// 会误判新站。落盘副本不动——新内容成功后会覆盖它，覆盖前先铺旧内容
  /// 也比白屏转圈好。
  void clear() {
    _baseline.clear();
    _degraded.clear();
    _lastHome.clear();
    _generation++;
  }

  String _encode(VodHome home) => jsonEncode(<String, dynamic>{
        't': _now().millisecondsSinceEpoch,
        'c': home.categories
            .map((c) => <String>[c.id, c.name])
            .toList(growable: false),
        'l': home.items
            .map((item) => <String>[
                  item.id,
                  item.name,
                  item.pic,
                  item.remarks,
                  item.year,
                  item.area,
                  item.typeName,
                ])
            .toList(growable: false),
      });

  VodHome? _decode(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final ts = map['t'];
      if (ts is! int) return null;
      if (_now().difference(DateTime.fromMillisecondsSinceEpoch(ts)) > _persistTtl) {
        return null;
      }
      String cell(List<dynamic> row, int index) =>
          index < row.length ? '${row[index]}' : '';
      final categories = ((map['c'] as List?) ?? const <dynamic>[])
          .whereType<List>()
          .map((row) => VodCategory(id: cell(row, 0), name: cell(row, 1)))
          .toList(growable: false);
      final items = ((map['l'] as List?) ?? const <dynamic>[])
          .whereType<List>()
          .map((row) => VodItem(
                id: cell(row, 0),
                name: cell(row, 1),
                pic: cell(row, 2),
                remarks: cell(row, 3),
                year: cell(row, 4),
                area: cell(row, 5),
                typeName: cell(row, 6),
              ))
          .toList(growable: false);
      return VodHome(categories: categories, items: items);
    } catch (_) {
      // 缓存损坏（旧版本格式、写一半）就当没有，绝不能挡住正常加载。
      return null;
    }
  }
}
