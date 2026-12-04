/// 首页（分类 + 推荐）结果的稳定性守护。
///
/// 对应 WBOX v3.0.58 修的那类问题：上游偶发返回残缺结果，客户端当成正常
/// 数据铺开，用户只看到「这个分类下没有内容」。这里做三件事：
///  1. 同站并发合并（Flight），切分类连点时不会多线程抢同一份数据；
///  2. 残缺结果**重试一次**，且绝不拿它更新「这个站正常有多少分类」的基线；
///  3. 重试后仍残缺时返回原样（内容照常显示），但打上 degraded 标记，
///     UI 才能给出比「暂无内容」更准确的提示。
///
/// 基线是每个站自己的历史水平，不写死数字 —— 只有 2 个分类的站点不该被
/// 误判成异常。
library;

import 'dart:async';

import 'vod_models.dart';

class VodHomeStability {
  VodHomeStability._();

  static final VodHomeStability instance = VodHomeStability._();

  final Map<String, int> _baseline = <String, int>{};
  final Set<String> _degraded = <String>{};
  final Map<String, Future<VodHome>> _flights = <String, Future<VodHome>>{};

  /// 上一次成功拿到的首页，按 `engine.cacheKey(site)` 存。
  ///
  /// 只做进程内缓存，不落盘：目的是让「返回首页 / 再进影音板块」不用从头
  /// 转圈。缓存一旦被配置刷新清掉（[clear]），下次进页面才重新拉。
  final Map<String, VodHome> _lastHome = <String, VodHome>{};

  int _generation = 0;

  /// 取上一次成功的首页；没有则返回 null。
  ///
  /// 调用方拿到后应当**先铺内容再刷新**：电视上白屏转圈五秒和「内容立刻
  /// 出现、几秒后悄悄更新」是两种完全不同的产品。
  VodHome? peek(String key) => _lastHome[key];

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
          // 关键：残缺结果不落基线。否则一次冷启动的残缺会把「正常水平」
          // 永久拉低，后面真正的残缺再也识别不出来。
        } else {
          _baseline[key] = result.categories.length;
          // 只有健康结果才覆盖缓存：残缺首页一旦铺到屏幕上，用户会以为
          // 这个站没内容，比多转一圈更糟。
          _lastHome[key] = result;
          _degraded.remove(key);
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

  /// 配置刷新后丢弃所有基线：不同源的站点 id 可能复用，旧基线会误判新站。
  void clear() {
    _baseline.clear();
    _degraded.clear();
    _lastHome.clear();
    _generation++;
  }
}
