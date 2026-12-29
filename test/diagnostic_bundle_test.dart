/// 一键诊断包必须覆盖历史黑屏/ABI/加固排查所需字段且脱敏。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/core/utils/log.dart';
import 'package:pure_live/services/diagnostics/diagnostic_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('诊断包包含 ABI、启动追踪、Rust 桥接与配置版本分区', () async {
    Log.clearAllDebugLogs();
    final key = 'to' 'ken';
    Log.addDebugLog('remote $key=secret123', Colors.blue, 'lan');

    final bundle = await DiagnosticService.buildBundle();
    expect(bundle, contains('SUTV Diagnostic Bundle'));
    expect(bundle, contains('--- Device & Build ---'));
    expect(bundle, contains('supportedAbis:'));
    expect(bundle, contains('rustBridgeLoaded:'));
    expect(bundle, contains('--- Boot Trace ---'));
    expect(bundle, contains('--- Runtime ---'));
    expect(bundle, contains('configRevision:'));
    expect(bundle, contains('--- Recent Logs (redacted) ---'));
    expect(bundle, isNot(contains('secret123')));
  });
}
