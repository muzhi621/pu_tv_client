import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/services/vod/vod_play_result.dart';

/// 回归：网盘类站点播放地址全部为空。
///
/// FongMi/catvod 的 playerContent 允许 url 为字符串/数组/对象三种形态，
/// 且真实地址可由 playUrl 前缀 + url 拼成（Result.getRealUrl）。客户端此前
/// 只读 json['url'] 且用 vodText 强转，网盘站把 host 放 playUrl 就读出空串。
void main() {
  group('vodPlayUrl 三种形态', () {
    test('字符串直接返回', () {
      expect(vodPlayUrl('https://x/a.m3u8'), 'https://x/a.m3u8');
    });

    test('数组按 [名称, 地址] 成对取地址', () {
      expect(
        vodPlayUrl(['高清', 'https://x/hd.m3u8', '标清', 'https://x/sd.m3u8']),
        'https://x/hd.m3u8',
      );
    });

    test('对象按 position 选 values', () {
      expect(
        vodPlayUrl({
          'values': [
            {'n': '高清', 'v': 'https://x/hd.m3u8'},
            {'n': '标清', 'v': 'https://x/sd.m3u8'},
          ],
          'position': 1,
        }),
        'https://x/sd.m3u8',
      );
    });

    test('空值返回空串', () {
      expect(vodPlayUrl(null), '');
      expect(vodPlayUrl(<dynamic>[]), '');
    });
  });

  group('parseVodPlayFields 前缀拼接', () {
    test('playUrl 作 host 前缀时与 url 拼接', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': '/d/abc.mp4',
        'playUrl': 'https://pan.example.com',
      });
      expect(fields.url, 'https://pan.example.com/d/abc.mp4');
      expect(fields.parse, 0);
    });

    test('url 为空时退回 playUrl 本身（网盘直链常见形态）', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': '',
        'playUrl': 'https://pan.example.com/f/abc.mp4',
      });
      expect(fields.url, 'https://pan.example.com/f/abc.mp4');
    });

    test('json:/parse: 是解析器指令，不拼进地址', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': 'https://page.example.com/watch?id=1',
        'playUrl': 'json:https://parse.example.com/?url=',
      });
      expect(fields.url, 'https://page.example.com/watch?id=1');
    });

    test('jx=1 等同 parse=1，需解析时地址用 url 主体', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': ['播放页', 'https://page.example.com/watch?id=1'],
        'jx': 1,
      });
      expect(fields.parse, 1);
      expect(fields.url, 'https://page.example.com/watch?id=1');
    });

    test('parse=1 且 url 为空时退回 playUrl（网盘类批量为空）', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': '',
        'playUrl': 'https://pan.example.com/f/abc.mp4',
        'parse': 1,
      });
      expect(fields.parse, 1);
      expect(fields.url, 'https://pan.example.com/f/abc.mp4');
    });

    test('parse=1 且 playUrl 是指令时不能被当成地址', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': '',
        'playUrl': 'json:https://parse.example.com/?url=',
        'parse': 1,
      });
      expect(fields.url, '');
    });

    test('无 playUrl 时地址就是 url', () {
      final fields = parseVodPlayFields(<String, dynamic>{
        'url': 'https://x/a.m3u8',
      });
      expect(fields.url, 'https://x/a.m3u8');
    });
  });
}
