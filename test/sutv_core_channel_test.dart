/// 锁住 Rust 核心层 MethodChannel 的契约：通道名、方法名、JSON 编码与解码。
/// 不依赖真实 .so，CI 上可直接运行。
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/core/rust/sutv_core.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('pure_live/rust_core');

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('encodes op and inputJson and decodes the JSON object', () async {
    MethodCall? captured;
    messenger.setMockMethodCallHandler(channel, (call) async {
      captured = call;
      return jsonEncode(<String, dynamic>{
        'schemaVersion': 1,
        'warnings': <String>[],
      });
    });

    final result = await SutvCore.call('normalize_document', <String, dynamic>{
      'schemaVersion': 1,
    });

    expect(captured?.method, 'call');
    expect(captured?.arguments['op'], 'normalize_document');
    expect(
      jsonDecode(captured!.arguments['inputJson'] as String),
      <String, dynamic>{'schemaVersion': 1},
    );
    expect(result['schemaVersion'], 1);
  });

  test('passes a pre-encoded inputJson string through unchanged', () async {
    MethodCall? captured;
    messenger.setMockMethodCallHandler(channel, (call) async {
      captured = call;
      return '{"code":0}';
    });

    final result = await SutvCore.call('parse_m3u', '{"content":"#EXTM3U"}');

    expect(captured?.arguments['inputJson'], '{"content":"#EXTM3U"}');
    expect(result['code'], 0);
  });
}
