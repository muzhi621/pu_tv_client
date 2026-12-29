/// 凭证落点诊断只输出文件名/键名/长度，不泄露 Cookie 明文。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/pan_config_service.dart';

void main() {
  test('诊断输出包含 jar 落点、键名与夸克排除说明且不含 Cookie 值', () async {
    final rows = await PanConfigService.diagnostic();
    expect(rows, isNotEmpty);
    for (final row in rows) {
      expect(row['file'], PanConfigService.jarPrefsFile);
      expect(row['keys'], isA<List<String>>());
      expect((row['keys'] as List<String>).every((k) => k.startsWith('wex_')), isTrue);
      expect(row.containsKey('value'), isFalse);
      expect(row.containsKey('cookie'), isFalse);
    }
    final quark = rows.firstWhere((row) => row['id'] == 'quark');
    expect(quark['note'], contains('jar 自管'));
  });
}
