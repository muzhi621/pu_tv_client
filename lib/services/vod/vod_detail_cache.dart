/// 点播详情的内存缓存。
///
/// 借鉴 WBOX（GPL-3.0）NetCache 的三条思路，但按 Flutter 的实际约束重写：
///  1. **Flight 合并**：同一部片并发进入只放一次请求，后来者等同一个 Future；
///  2. **generation 防串台**：配置刷新/清缓存后，旧的在途请求即使回来也不写入；
///  3. **陈旧可用**：刚过期的条目先交出去，后台刷新；刷新失败也不把旧内容撤掉。
///
/// 为什么是内存缓存而不是 Hive：VodDetail 是普通 Dart 对象（lines/episodes
/// 嵌套），落盘要写序列化与迁移，而详情的价值只在同一次进程内——退出全屏、
/// 返回重进才需要它。重启后重新拉一次是可接受的。
library;

import 'dart:async';
import 'dart:collection';

import 'vod_models.dart';

class VodDetailCache {
  VodDetailCache._({DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// 测试专用：可注入时钟，不用真的等两小时来验证 TTL 与陈旧分支。
  factory VodDetailCache.forTest({DateTime Function()? now}) =>
      VodDetailCache._(now: now);

  static final VodDetailCache instance = VodDetailCache._();

  final DateTime Function() _now;

  static const int maxEntries = 64;
  static const Duration ttl = Duration(hours: 2);

  /// 过期后仍可「先用旧的、后台换新的」的宽限期。再久就不敢给了：
  /// 选集地址常带时效签名，太旧的内容交出去等于必然播放失败。
  static const Duration staleGrace = Duration(minutes: 10);

  /// 正在看的片子在这段时间内不参与 LRU 淘汰。
  static const Duration pinDuration = Duration(hours: 2);

  final LinkedHashMap<String, _Entry> _entries = LinkedHashMap<String, _Entry>();
  final Map<String, Future<VodDetail>> _flights = <String, Future<VodDetail>>{};

  /// 配置刷新时递增；在途请求回来发现 generation 变了就丢弃结果。
  int _generation = 0;

  /// 同步取已缓存的详情，用于进入页面时先铺内容、不再闪「正在读取详情」。
  /// 访问会把它挪到 LRU 队尾。
  VodDetail? peek(String key) {
    final entry = _entries[key];
    if (entry == null) return null;
    _entries.remove(key);
    _entries[key] = entry;
    return entry.detail;
  }

  /// 取详情。[loader] 只在没有可用缓存且没有同键在途请求时执行。
  Future<VodDetail> load(String key, Future<VodDetail> Function() loader) {
    final entry = _entries[key];
    final now = _now();
    final age = entry == null ? null : now.difference(entry.storedAt);

    if (age != null && age < ttl) return Future<VodDetail>.value(entry!.detail);

    final flying = _flights[key];
    if (flying != null) return flying;

    final completer = Completer<VodDetail>();
    // 先登记再启动：loader 可能同步完成，反过来会留下永远不移除的 in-flight。
    _flights[key] = completer.future;
    // 陈旧结果分支没人 await completer.future，失败必须就地吞掉，
    // 否则 Flutter 会把它当未处理异常。
    unawaited(completer.future.then<void>((_) {}, onError: (Object _, StackTrace __) {}));
    unawaited(_run(key, loader, completer, _generation));

    if (entry != null && age! < ttl + staleGrace) {
      return Future<VodDetail>.value(entry.detail);
    }
    return completer.future;
  }

  Future<void> _run(
    String key,
    Future<VodDetail> Function() loader,
    Completer<VodDetail> completer,
    int generation,
  ) async {
    try {
      final detail = await loader();
      if (generation == _generation) {
        _entries.remove(key);
        _entries[key] = _Entry(detail, _now());
        _evict();
      }
      if (!completer.isCompleted) completer.complete(detail);
    } catch (error, stack) {
      // 刷新失败保留旧条目：网络抖动时不该把上次能看的内容也一起清掉。
      if (!completer.isCompleted) completer.completeError(error, stack);
    } finally {
      // 只在仍是自己登记的那个 Future 时移除：清缓存后可能已经登记了新的
      // flight，旧的 finally 不能把新的也一起摘掉。
      if (identical(_flights[key], completer.future)) _flights.remove(key);
    }
  }

  /// 标记「正在看」。被标记的条目不参与 LRU 淘汰，避免翻了几部片就把
  /// 当前这部挤掉、从播放页返回再进又是一次全量请求。
  void pin(String key) {
    final entry = _entries[key];
    if (entry != null) entry.pinnedUntil = _now().add(pinDuration);
  }

  void unpin(String key) {
    final entry = _entries[key];
    if (entry != null) entry.pinnedUntil = null;
  }

  /// 只清匹配的键；不清在途请求（那会打断播放器正在等的 Future），
  /// generation 保证它们回来时不会污染新配置。
  void invalidateWhere(bool Function(String key) test) {
    _entries.removeWhere((key, _) => test(key));
    _generation++;
  }

  void clear() {
    _entries.clear();
    _generation++;
  }

  void _evict() {
    final now = _now();
    while (_entries.length > maxEntries) {
      String? victim;
      for (final candidate in _entries.entries) {
        final until = candidate.value.pinnedUntil;
        if (until != null && now.isBefore(until)) continue;
        victim = candidate.key;
        break;
      }
      // 全是正在看的，宁可暂时超过上限，也不淘汰用户当前的内容。
      if (victim == null) return;
      _entries.remove(victim);
    }
  }

  static String keyFor(String siteKey, String vodId) => '$siteKey|$vodId';
}

class _Entry {
  _Entry(this.detail, this.storedAt);

  final VodDetail detail;
  final DateTime storedAt;
  DateTime? pinnedUntil;
}
