/// 播放结果字段解析：把 spider `playerContent` 返回的 JSON 收敛成一个地址。
///
/// ## 为什么单独一层
///
/// catvod/FongMi 的 `playerContent` 契约允许 `url` 是三种形态（见 WBOX
/// `Result` / `UrlAdapter`）：
///
/// * 字符串：`"url": "https://x/a.m3u8"`
/// * 数组：`"url": ["高清", "https://x/hd.m3u8", "标清", "https://x/sd.m3u8"]`
/// * 对象：`"url": {"values":[{"n":"高清","v":"..."}],"position":0}`
///
/// 并且真正的播放地址可以由 `playUrl` 前缀 + `url` 拼成（FongMi
/// `Result.getRealUrl() = getPlayUrl() + getUrl().v()`）。网盘类 spider
/// 普遍把 host 放 `playUrl`、路径放 `url`；只取 `url` 会把地址读成空串，
/// 表现为「网盘类播放地址全部为空」。
///
/// 纯函数、不依赖 Flutter，便于单测覆盖三种 url 形态与前缀拼接。
library;

String _text(Object? value) => value == null ? '' : value.toString().trim();

int _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}

/// 从 `url` 字段取出选中的地址。三种形态都接；无法识别返回空串。
String vodPlayUrl(Object? raw) {
  if (raw == null) return '';
  if (raw is String) return raw.trim();
  if (raw is List) {
    // 数组按 [名称1, 地址1, 名称2, 地址2] 成对；奇数位才是地址。
    // 也有 spider 直接塞纯地址数组，所以对每一项都试一次。
    for (var i = 1; i < raw.length; i += 2) {
      final value = _text(raw[i]);
      if (value.isNotEmpty) return value;
    }
    for (final item in raw) {
      final value = _text(item);
      if (value.isNotEmpty) return value;
    }
    return '';
  }
  if (raw is Map) {
    final values = raw['values'];
    if (values is List && values.isNotEmpty) {
      final rawPosition = _int(raw['position']).clamp(0, values.length - 1);
      final selected = values[rawPosition];
      if (selected is Map) {
        final value = _text(selected['v'] ?? selected['url']);
        if (value.isNotEmpty) return value;
      }
      final value = _text(selected);
      if (value.isNotEmpty) return value;
    }
    // 对象形态也接受直接的 {"v": "..."} / {"url": "..."} 简写。
    return _text(raw['v'] ?? raw['url']);
  }
  return _text(raw);
}

/// 播放结果的规范化视图。
class VodPlayFields {
  const VodPlayFields({
    required this.url,
    required this.parse,
    required this.playUrl,
  });

  /// 可直接交给播放器的地址（已拼好 playUrl 前缀）。
  final String url;

  /// 0 = 直链；1 = 需嗅探/解析。`parse` 与 `jx` 任一为 1 都算需解析。
  final int parse;

  /// 原始 `playUrl`，保留给 UI 判断 `json:` / `parse:` 指令。
  final String playUrl;
}

/// 解析 `playerContent` 返回的字段。
///
/// [json] 已经过 `vodServerError` 校验，这里只负责地址与解析标记。
VodPlayFields parseVodPlayFields(Map<String, dynamic> json) {
  final url = vodPlayUrl(json['url']);
  final playUrl = _text(json['playUrl']);
  final parse = (_int(json['parse']) == 1 || _int(json['jx']) == 1) ? 1 : 0;

  // FongMi 的 getRealUrl() = playUrl + url：playUrl 是 host/协议前缀，
  // url 是路径。只有 url 时照用；只有 playUrl 且看起来是地址时也照用。
  // `json:` / `parse:` 是解析器指令而非地址前缀，不做拼接。
  final directive = playUrl.startsWith('json:') || playUrl.startsWith('parse:');
  String resolved;
  if (parse == 1) {
    // 需解析：把真实页面地址交给 UI 嗅探。但部分网盘 spider 把地址放在
    // playUrl、url 留空，这时不能因为 parse=1 就丢掉它——否则表现为
    // 「网盘类播放地址全部为空」。指令型 playUrl 不是地址，仍不采用。
    resolved = url.isNotEmpty ? url : (directive ? '' : playUrl);
  } else if (directive) {
    resolved = url;
  } else if (playUrl.isNotEmpty && url.isNotEmpty) {
    resolved = '$playUrl$url';
  } else {
    resolved = url.isNotEmpty ? url : playUrl;
  }

  return VodPlayFields(url: resolved, parse: parse, playUrl: playUrl);
}
