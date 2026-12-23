import 'package:pure_live/exports/common_export.dart';

/// Resolves the HTTP headers used to read a media stream.
///
/// The 34 live platform adapters were retired; only the IPTV header policy
/// remains here. Other streams fall back to the headers declared by the room
/// itself, so IPTV and TVBox VOD playback keep their request headers intact.
class PlaybackHeaderResolver {
  const PlaybackHeaderResolver._();

  static Future<Map<String, String>> resolve({
    required String platform,
    String roomId = '',
    Map<String, String> roomHeaders = const <String, String>{},
  }) async {
    final normalizedPlatform = platform.trim().toLowerCase();
    final Map<String, String> headers;

    switch (normalizedPlatform) {
      case Sites.iptvSite:
        headers = {...HttpHeaderPolicy.normalize(roomHeaders)};
      default:
        headers = roomHeaders;
    }

    return HttpHeaderPolicy.normalize(headers);
  }
}
