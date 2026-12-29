import 'dart:async';
import 'dart:convert';

import 'package:pure_live/core/utils/hive_pref_util.dart';

/// Device-local success/failure counters for VOD sites.
///
/// Strictly local: never written into the delivered config document, never
/// sent to the cloud, never bumps `revision`. Health sorting is opt-in and
/// defaults off so the configured order stays authoritative.
class VodSiteLocalStats {
  const VodSiteLocalStats({
    this.ok = 0,
    this.fail = 0,
    this.lastOkAt = 0,
    this.lastFailAt = 0,
  });

  final int ok;
  final int fail;
  final int lastOkAt;
  final int lastFailAt;

  factory VodSiteLocalStats.fromJson(dynamic raw) {
    if (raw is! Map) return const VodSiteLocalStats();
    return VodSiteLocalStats(
      ok: (raw['ok'] as num?)?.toInt() ?? 0,
      fail: (raw['fail'] as num?)?.toInt() ?? 0,
      lastOkAt: (raw['lastOkAt'] as num?)?.toInt() ?? 0,
      lastFailAt: (raw['lastFailAt'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'fail': fail,
        'lastOkAt': lastOkAt,
        'lastFailAt': lastFailAt,
      };
}

class VodSiteStatsStore {
  VodSiteStatsStore._();

  static const String _statsKey = 'vod_site_local_stats';
  static const String _enabledKey = 'vod_health_sort_enabled';
  static const int _maxEntries = 2000;

  static Map<String, VodSiteLocalStats> _stats = _load();
  static bool _enabled = HivePrefUtil.getBool(_enabledKey) ?? false;

  static bool get enabled => _enabled;
  static Map<String, VodSiteLocalStats> get stats => Map<String, VodSiteLocalStats>.unmodifiable(_stats);

  static Map<String, VodSiteLocalStats> _load() {
    final raw = HivePrefUtil.getString(_statsKey);
    if (raw == null || raw.isEmpty) return <String, VodSiteLocalStats>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, VodSiteLocalStats>{};
      return decoded.map(
        (key, value) => MapEntry(key.toString(), VodSiteLocalStats.fromJson(value)),
      );
    } catch (_) {
      return <String, VodSiteLocalStats>{};
    }
  }

  static Future<void> setEnabled(bool value) async {
    _enabled = value;
    HivePrefUtil.setBool(_enabledKey, value);
  }

  static void recordSuccess(String siteId) {
    if (siteId.isEmpty) return;
    final old = _stats[siteId] ?? const VodSiteLocalStats();
    _stats[siteId] = VodSiteLocalStats(
      ok: old.ok + 1,
      fail: old.fail,
      lastOkAt: DateTime.now().millisecondsSinceEpoch,
      lastFailAt: old.lastFailAt,
    );
    _trimAndPersist();
  }

  static void recordFailure(String siteId) {
    if (siteId.isEmpty) return;
    final old = _stats[siteId] ?? const VodSiteLocalStats();
    _stats[siteId] = VodSiteLocalStats(
      ok: old.ok,
      fail: old.fail + 1,
      lastOkAt: old.lastOkAt,
      lastFailAt: DateTime.now().millisecondsSinceEpoch,
    );
    _trimAndPersist();
  }

  static Future<void> reset() async {
    _stats = <String, VodSiteLocalStats>{};
    HivePrefUtil.remove(_statsKey);
  }

  static void _trimAndPersist() {
    if (_stats.length > _maxEntries) {
      final keys = _stats.keys.toList(growable: false)..sort();
      for (final key in keys.take(_stats.length - _maxEntries)) {
        _stats.remove(key);
      }
    }
    unawaited(_persist());
  }

  static Future<void> _persist() async {
    try {
      HivePrefUtil.setString(
        _statsKey,
        jsonEncode(_stats.map((key, value) => MapEntry(key, value.toJson()))),
      );
    } catch (_) {
      // A full or unavailable preference store must not interrupt playback.
    }
  }
}
