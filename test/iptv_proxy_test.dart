/// IPTV 订阅里常见的「本地代理占位地址」回归网。
///
/// `http://127.0.0.1:1/proxy?yds=...&url=<真实地址>` 在任何普通设备上都连不上，
/// 但源站数据里仍在用。播放映射层解包内层地址，不改数据库原始行。
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/modules/live/iptv/platform/iptv_site.dart';

void main() {
  test('解出 127.0.0.1:1 代理里的真实地址', () {
    const raw = 'http://127.0.0.1:1/proxy?yds=hxq&url='
        'http%3A%2F%2Fccc.dnft.cc%2F5t6uxlang%2Fcom%2F2Fm5u8%2Findex.m3u8';
    expect(
      iptvPlayableUrl(raw),
      'http://ccc.dnft.cc/5t6uxlang/com/2Fm5u8/index.m3u8',
    );
  });

  test('非本地代理地址原样返回', () {
    const raw = 'https://live.example.com/cctv1.m3u8';
    expect(iptvPlayableUrl(raw), raw);
  });

  test('本地地址但没有 url 参数时不猜', () {
    const raw = 'http://127.0.0.1:1/proxy?yds=hxq';
    expect(iptvPlayableUrl(raw), raw);
  });
}
