/// 39888 与 8888 共用同一 6 位配对码，且 8888 的所有写操作与敏感读操作
/// 默认必须携带配对码；只放行只读发现与静态资源。
library;

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/remote_sync/lan_pairing.dart';
import 'package:pure_live/services/remote_sync/remote_sync_protocol.dart';

void main() {
  test('默认强制配对码，旋转后旧码失效', () {
    expect(LanPairingCode.required, isTrue);

    final oldCode = LanPairingCode.rotate();
    expect(oldCode, hasLength(RemoteSyncProtocol.pairingCodeLength));
    expect(LanPairingCode.verify(oldCode), isTrue);
    expect(
      LanPairingCode.verify(' ${oldCode.substring(0, 3)} ${oldCode.substring(3)} '),
      isTrue,
    );

    var next = LanPairingCode.rotate();
    while (next == oldCode) {
      next = LanPairingCode.rotate();
    }
    expect(LanPairingCode.verify(oldCode), isFalse);
    expect(LanPairingCode.verify(next), isTrue);
  });

  test('只读发现与静态资源免鉴权，API 与 ws 需配对码', () {
    final code = LanPairingCode.rotate();
    var wrong = RemoteSyncProtocol.newPairingCode(Random(code.hashCode ^ 0x5f3759df));
    while (wrong == code) {
      wrong = RemoteSyncProtocol.newPairingCode(Random(wrong.hashCode ^ 0x9e3779b9));
    }
    bool allowed(String method, String path, {String? header, String? query}) =>
        LanPairingCode.allows(
          method: method,
          path: path,
          headerCode: header,
          queryCode: query,
          requiredOverride: true,
        );

    expect(allowed('GET', RemoteSyncProtocol.apiStatus), isTrue);
    expect(allowed('GET', LanPairingCode.apiVersion), isTrue);
    expect(allowed('GET', '/index.html'), isTrue);
    expect(allowed('GET', '/assets/app.js'), isTrue);

    for (final path in <String>[
      '/api/log/stream',
      '/api/pan/credentials',
      '/api/backup/export',
      '/api/cookie',
      '/ws',
    ]) {
      expect(allowed('GET', path), isFalse, reason: '无码应拒绝 $path');
      expect(allowed('POST', path, header: wrong), isFalse, reason: '错码应拒绝 $path');
      expect(allowed('GET', path, header: code), isTrue, reason: '正确码应放行 $path');
    }

    // WebSocket 浏览器构造不支持自定义头，允许 pair 查询参数。
    expect(allowed('GET', '/ws', query: code), isTrue);
    // 请求头优先：同时带了错码头时不接受 query 兜底，避免歧义。
    expect(allowed('GET', '/ws', header: wrong, query: code), isFalse);
    expect(allowed('GET', '/ws', header: '', query: wrong), isFalse);
  });

  test('过渡开关关闭时全量放行', () {
    expect(
      LanPairingCode.allows(
        method: 'POST',
        path: '/api/cookie',
        requiredOverride: false,
      ),
      isTrue,
    );
  });
}
