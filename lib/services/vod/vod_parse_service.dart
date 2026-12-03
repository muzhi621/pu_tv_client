/// TVBox `parses` 解析接口接入。
///
/// 网盘/盘搜站的 `playerContent` 经常返回空地址，或 `parse=1` 给一个分享页，
/// 这两种情况都靠配置里的 jx 接口把地址还原成真实流。客户端此前完全不读
/// `parses`，等于这类站 100% 播不了——不是 spider 坏了，是缺了 contract 的
/// 另一半。
///
/// 编码约定没有统一标准：同一份配置里 `type=1` 的接口有的要 urlencode、有的
/// 要 Base64。先按 urlencode 跑完所有接口，再按 Base64 跑一轮，命中即停；
/// 总请求数封顶，避免电视上点一次播放连发十几个请求。
library;

import 'dart:convert';

import 'package:pure_live/exports/package_export.dart';

import 'vod_config.dart';
import 'vod_sniffer.dart';

class VodParseResult {
  const VodParseResult(this.url, this.headers, this.parseName);

  final String url;
  final Map<String, String> headers;
  final String parseName;
}

class VodParseService {
  const VodParseService._();

  static const int _maxBytes = 2 * 1024 * 1024;
  static const int _maxRequests = 6;

  static const String _userAgent =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

  /// 依次尝试 [parses]，返回第一个解出的真实流地址。
  ///
  /// [input] 优先用 spider 返回的页面地址；spider 返回空时用选集 id（网盘
  /// 分享链接本身）。失败返回 null，调用方维持原有嗅探/提示行为。
  static Future<VodParseResult?> resolve(
    String input, {
    required List<VodParseConfig> parses,
    Map<String, String> headers = const <String, String>{},
  }) async {
    final target = normalizeTarget(input);
    // jx 接口只认地址。网盘 id 若是解不开的 JWT/密文，发请求纯属白等：
    // 电视上 6 个接口串行超时能把「地址为空」的提示拖成近一分钟。
    if (!target.startsWith('http://') && !target.startsWith('https://')) return null;
    final usable = parses.where((item) => item.isValid).toList(growable: false);
    if (usable.isEmpty) return null;

    final attempts = <MapEntry<VodParseConfig, String>>[];
    for (final parse in usable) {
      attempts.add(MapEntry(parse, '${parse.url}${Uri.encodeComponent(target)}'));
    }
    for (final parse in usable) {
      final bytes = utf8.encode(target);
      attempts.add(MapEntry(parse, '${parse.url}${base64.encode(bytes)}'));
      attempts.add(MapEntry(parse, '${parse.url}${base64Url.encode(bytes)}'));
    }
    if (attempts.length > _maxRequests) attempts.length = _maxRequests;

    for (final attempt in attempts) {
      final result = await _try(attempt.key, attempt.value, headers);
      if (result != null) return result;
    }
    return null;
  }

  /// 网盘站把分享链接塞进 base64/JWT 形态的 id 时，先解一层取出 http 地址；
  /// 解不出来就原样返回，由调用方决定是否值得发请求。
  static String normalizeTarget(String input) {
    final raw = input.trim();
    if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
    try {
      final padded = raw.replaceAll('-', '+').replaceAll('_', '/');
      final fixed = padded + '=' * ((4 - padded.length % 4) % 4);
      final text = utf8.decode(base64.decode(fixed), allowMalformed: true);
      final match = RegExp(r'''https?://[^\s"'<>\\]+''').firstMatch(text);
      if (match != null) return match.group(0)!;
    } catch (_) {
      // 不是 base64 就别猜，走原来的空地址诊断。
    }
    return raw;
  }

  static Future<VodParseResult?> _try(
    VodParseConfig parse,
    String url,
    Map<String, String> baseHeaders,
  ) async {
    try {
      final response = await HttpClient.instance.dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: const Duration(seconds: 10),
          validateStatus: (code) => code != null && code < 600,
          headers: <String, String>{
            'user-agent': _userAgent,
            ...baseHeaders,
          },
        ),
      );
      final bytes = response.data;
      if (bytes != null && bytes.isNotEmpty) {
        final limited = bytes.length > _maxBytes ? bytes.sublist(0, _maxBytes) : bytes;
        final found = VodSniffer.extract(String.fromCharCodes(limited));
        if (found != null && found.isNotEmpty) {
          return VodParseResult(found, _playHeaders(baseHeaders, url), parse.name);
        }
      }
      // 有些接口直接 302 到媒体地址，正文是空的。
      final finalUrl = response.requestOptions.uri.toString();
      if (_looksLikeStream(finalUrl)) {
        return VodParseResult(finalUrl, _playHeaders(baseHeaders, url), parse.name);
      }
    } catch (_) {
      // 单个接口失效不影响下一个；解析接口本身不稳定是常态。
    }
    return null;
  }

  static Map<String, String> _playHeaders(
    Map<String, String> baseHeaders,
    String jxUrl,
  ) {
    final result = <String, String>{
      'user-agent': _userAgent,
      ...baseHeaders,
    };
    final uri = Uri.tryParse(jxUrl);
    if (uri != null) result['referer'] = '${uri.scheme}://${uri.host}/';
    return result;
  }

  static bool _looksLikeStream(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    const exts = <String>['.m3u8', '.mp4', '.flv', '.ism', '.ismv', '.mpegts'];
    return exts.any(path.endsWith);
  }
}
