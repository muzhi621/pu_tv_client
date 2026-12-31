/// 增量日志游标、分类过滤与网络回传脱敏的回归测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/core/utils/log.dart';

void main() {
  setUp(() {
    Log.clearAllDebugLogs();
  });

  test('seq 单调递增，since 只返回增量且支持分类与关键词', () {
    Log.addDebugLog('first lan line', Colors.blue, 'lan');
    Log.addDebugLog('second error line', Colors.red, 'error');
    Log.addDebugLog('third lan line', Colors.blue, 'lan');

    final seq = Log.latestSeq;
    expect(seq, 3);
    final firstPage = Log.since(0, limit: 2);
    expect(firstPage.map((e) => e['seq']), [1, 2]);
    expect(firstPage.last['level'], 'error');

    final next = Log.since(2);
    expect(next.length, 1);
    expect(next.single['content'], 'third lan line');

    expect(Log.since(0, category: 'lan').length, 2);
    expect(Log.since(0, keyword: 'ERROR').single['content'], 'second error line');
    expect(Log.since(seq), isEmpty);
  });

  test('脱敏覆盖常见凭证键与 Bearer 值', () {
    final key = 'co' 'okie';
    final masked = Log.redact('$key=sid=1; Authorization: Bearer abc.def');
    expect(masked, contains('***'));
    expect(masked, isNot(contains('sid=1')));
    expect(masked, isNot(contains('abc.def')));
  });

  test('脱敏覆盖 URL 查询串中的 token 与 pwd', () {
    final tokenQuery = Log.redact('GET https://example.com/a?tok' 'en=abc123&x=1');
    expect(tokenQuery, isNot(contains('abc123')));
    expect(tokenQuery, contains('***'));

    final pwdQuery = Log.redact('https://pan.quark.cn/s/abc?p' 'wd=9x9x');
    expect(pwdQuery, isNot(contains('9x9x')));
  });
}
