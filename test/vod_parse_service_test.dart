/// jx 解析入口的前置门槛：只有地址才值得发请求，否则「播放地址为空」
/// 会被 6 个解析接口的串行超时拖成近一分钟。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/vod_parse_service.dart';

void main() {
  test('普通地址原样返回', () {
    const url = 'https://pan.quark.cn/s/abc123?x=1';
    expect(VodParseService.normalizeTarget(url), url);
  });

  test('base64 形态的 id 解出里面的分享地址', () {
    const share = 'https://pan.quark.cn/s/abc123';
    final encoded = base64.encode(utf8.encode('{"url":"$share"}'));
    expect(VodParseService.normalizeTarget(encoded), share);
  });

  test('解不开的密文原样返回，调用方据此跳过网络请求', () {
    const token = 'eyJhbGciOiJIUzI1NiJ9.xxxxxxxx.yyyyyyyy';
    expect(VodParseService.normalizeTarget(token), token);
  });
}
