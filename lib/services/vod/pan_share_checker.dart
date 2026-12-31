import 'dart:async';

import 'package:dio/dio.dart';
import 'package:pure_live/core/common/http_client.dart';
import 'package:pure_live/core/rust/sutv_core.dart';

/// Structured outcome of checking one pan share link.
class PanCheckResult {
  const PanCheckResult({
    required this.status,
    required this.provider,
    required this.normalizedUrl,
    this.httpStatus = 0,
    this.reason = '',
  });

  /// `valid`, `expired`, `need_password`, `unsupported` or `error`.
  final String status;
  final String provider;
  final String normalizedUrl;
  final int httpStatus;
  final String reason;
}

class _CachedResult {
  const _CachedResult(this.result, this.expiresAt);

  final PanCheckResult result;
  final DateTime expiresAt;
}

/// Checks whether a pan share link is still usable.
///
/// URL normalization and result classification come from the Rust core
/// (`parse_pan_share` / `classify_pan_probe`) with an identical Dart fallback so
/// a missing `libsutv_bridge.so` never breaks the feature. The network probe
/// stays on the existing Dio stack (proxy/UA/timeout policy) and never follows
/// redirects outside the allowlist.
class PanShareChecker {
  PanShareChecker._();

  static const int _maxConcurrency = 2;
  static const int _maxCacheEntries = 200;
  static const Duration _cacheTtl = Duration(seconds: 30);
  static const Duration _timeout = Duration(seconds: 5);
  static const Map<String, String> _hosts = <String, String>{
    'pan.quark.cn': 'quark',
    'pan.uc.cn': 'uc',
    'drive.uc.cn': 'uc',
    'pan.baidu.com': 'baidu',
    'www.aliyundrive.com': 'aliyun',
    'alipan.com': 'aliyun',
  };

  static final Map<String, _CachedResult> _cache = <String, _CachedResult>{};
  static final List<Completer<void>> _waiters = <Completer<void>>[];
  static int _inFlight = 0;

  static Future<PanCheckResult> check(String url, {String? password}) async {
    Map<String, dynamic> parsed;
    try {
      parsed = await SutvCore.call('parse_pan_share', <String, dynamic>{
        'url': url,
        if (password != null && password.trim().isNotEmpty) 'password': password.trim(),
      });
    } catch (_) {
      parsed = _parseFallback(url, password);
    }
    if (parsed['supported'] != true) {
      return PanCheckResult(
        status: 'unsupported',
        provider: '',
        normalizedUrl: '',
        reason: 'only quark, uc, baidu and aliyun share links are supported',
      );
    }

    final String normalizedUrl = parsed['normalizedUrl'] as String;
    final String provider = parsed['provider'] as String;
    final String pwd = (parsed['password'] as String?) ?? '';
    final String cacheKey = '$normalizedUrl|$pwd';
    final cached = _cache[cacheKey];
    if (cached != null && cached.expiresAt.isAfter(DateTime.now())) {
      return cached.result;
    }

    await _acquireSlot();
    try {
      final result = await _probe(provider, normalizedUrl, pwd);
      _remember(cacheKey, result);
      return result;
    } finally {
      _releaseSlot();
    }
  }

  /// FIFO slot hand-off: no polling delay, and a released slot is transferred
  /// directly to the oldest waiter so `_inFlight` never exceeds the cap.
  static Future<void> _acquireSlot() async {
    if (_inFlight < _maxConcurrency) {
      _inFlight++;
      return;
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    await waiter.future;
  }

  static void _releaseSlot() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
      return;
    }
    _inFlight--;
  }

  static void _remember(String key, PanCheckResult result) {
    final now = DateTime.now();
    if (_cache.length >= _maxCacheEntries) {
      _cache.removeWhere((_, value) => !value.expiresAt.isAfter(now));
      if (_cache.length >= _maxCacheEntries) {
        _cache.remove(_cache.keys.first);
      }
    }
    _cache[key] = _CachedResult(result, now.add(_cacheTtl));
  }

  static void clearCache() => _cache.clear();

  static Future<PanCheckResult> _probe(
    String provider,
    String normalizedUrl,
    String password,
  ) async {
    final String target = password.isEmpty ? normalizedUrl : '$normalizedUrl?pwd=$password';
    try {
      final response = await HttpClient.instance.dio.get<dynamic>(
        target,
        options: Options(
          followRedirects: false,
          connectTimeout: _timeout,
          receiveTimeout: _timeout,
          sendTimeout: _timeout,
          validateStatus: (_) => true,
        ),
      );
      final int status = response.statusCode ?? 0;
      // A 3xx from a pan provider usually points at a login/password page;
      // folding `Location` into the hint lets classification see it.
      final String location = response.headers.value('location') ?? '';
      final String body = response.data == null ? '' : response.data.toString();
      final String rawHint = '$location $body'.trim();
      final String hint = rawHint.length > 2048 ? rawHint.substring(0, 2048) : rawHint;
      try {
        final mapped = await SutvCore.call('classify_pan_probe', <String, dynamic>{
          'provider': provider,
          'httpStatus': status,
          'bodyHint': hint,
        });
        return PanCheckResult(
          status: mapped['status'] as String? ?? 'error',
          provider: provider,
          normalizedUrl: normalizedUrl,
          httpStatus: status,
          reason: mapped['reason'] as String? ?? '',
        );
      } catch (_) {
        final fallback = _classifyFallback(provider, status, hint);
        return PanCheckResult(
          status: fallback['status'] as String,
          provider: provider,
          normalizedUrl: normalizedUrl,
          httpStatus: status,
          reason: fallback['reason'] as String,
        );
      }
    } catch (error) {
      return PanCheckResult(
        status: 'error',
        provider: provider,
        normalizedUrl: normalizedUrl,
        reason: 'probe failed: $error',
      );
    }
  }

  /// Same allowlist as `sutv_pan::parse_share_url`, used only when the native
  /// library is unavailable.
  static Map<String, dynamic> _parseFallback(String input, String? password) {
    final unsupported = <String, dynamic>{'supported': false};
    final text = input.trim();
    if (text.isEmpty || text.length > 1024 || text.contains(RegExp(r'[\x00-\x1F\x7F]'))) return unsupported;
    if (!text.toLowerCase().startsWith('https://')) return unsupported;
    final withoutFragment = text.contains('#') ? text.substring(0, text.indexOf('#')) : text;
    final rest = withoutFragment.substring(8);
    final separator = rest.indexOf(RegExp(r'[/?]'));
    final end = separator < 0 ? rest.length : separator;
    final authority = rest.substring(0, end);
    if (authority.contains('@')) return unsupported;
    final host = authority.split(':').first.toLowerCase();
    final provider = _hosts[host];
    if (provider == null) return unsupported;
    if (authority.contains(':') && !authority.endsWith(':443')) return unsupported;

    final remainder = rest.substring(end);
    final queryIndex = remainder.indexOf('?');
    final path = queryIndex < 0 ? remainder : remainder.substring(0, queryIndex);
    final query = queryIndex < 0 ? '' : remainder.substring(queryIndex + 1);
    final shareId = path.startsWith('/s/') ? path.substring(3).split('/').first : '';
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(shareId)) return unsupported;

    var pwd = (password ?? '').trim();
    if (pwd.isEmpty) {
      for (final pair in query.split('&')) {
        final parts = pair.split('=');
        if (parts.length == 2 && (parts[0] == 'pwd' || parts[0] == 'sin')) {
          pwd = parts[1];
          break;
        }
      }
    }
    if (pwd.isNotEmpty && !RegExp(r'^[A-Za-z0-9_-]{1,32}$').hasMatch(pwd)) {
      return <String, dynamic>{'supported': false, 'reason': 'invalid share password'};
    }
    return <String, dynamic>{
      'supported': true,
      'provider': provider,
      'normalizedUrl': 'https://$host/s/$shareId',
      'shareId': shareId,
      'password': pwd,
    };
  }

  static Map<String, String> _classifyFallback(String provider, int status, String hint) {
    final lower = hint.toLowerCase();
    final needsPwd = lower.contains('pwd') || lower.contains('password') || lower.contains('提取码');
    if (status == 404 || status == 410) {
      return <String, String>{'status': 'expired', 'reason': 'share link is missing or expired'};
    }
    if (status == 401 || status == 403 || (status == 200 && needsPwd)) {
      return <String, String>{'status': 'need_password', 'reason': 'access code or login required'};
    }
    if (status == 200 || status == 302 || status == 304) {
      return <String, String>{'status': 'valid', 'reason': 'share link reachable'};
    }
    return <String, String>{'status': 'error', 'reason': 'unexpected provider response: $status'};
  }
}
