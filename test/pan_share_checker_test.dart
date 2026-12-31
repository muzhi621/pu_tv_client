/// 网盘分享链接白名单与不安全输入拦截（无网络请求）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/pan_share_checker.dart';

void main() {
  test('不支持的域名与非 https/私网地址直接判 unsupported，不发网络请求', () async {
    for (final url in <String>[
      'https://example.com/s/abc123',
      'HTTPS://example.com/s/abc123',
      'http://pan.quark.cn/s/abc123',
      'https://127.0.0.1/s/abc123',
      'https://user@pan.quark.cn/s/abc123',
      'https://pan.quark.cn:8443/s/abc123',
      'https://pan.quark.cn/s/abc123\r\nX-Injected: 1',
      'https://pan.quark.cn/s/abc\u0000123',
      'https:///s/abc123',
      'https://pan.quark.cn/s/',
    ]) {
      final result = await PanShareChecker.check(url);
      expect(result.status, 'unsupported', reason: '应拦截 $url');
      expect(result.provider, isEmpty);
      expect(result.normalizedUrl, isEmpty);
    }
  });

  test('非法提取码被拒绝而非抛异常', () async {
    final result = await PanShareChecker.check(
      'https://pan.quark.cn/s/abc123',
      password: 'bad pwd',
    );
    expect(result.status, 'unsupported');
  });
}
