import 'package:pure_live/core/utils/hive_pref_util.dart';

import 'remote_sync_protocol.dart';

/// Single in-process source of the 6-digit LAN pairing code.
///
/// The device-sync service (39888) and the web remote (8888) must enforce the
/// same code: the viewer scans one QR or types one code on the phone, and both
/// services accept it. Rotated whenever the sync server starts; never persisted
/// and never written to the log.
class LanPairingCode {
  LanPairingCode._();

  static const String _requiredPrefKey = 'lanPairingRequired';
  static const String apiVersion = '/api/version';

  static String _current = RemoteSyncProtocol.newPairingCode();

  static String get value => _current;

  static String rotate() {
    _current = RemoteSyncProtocol.newPairingCode();
    return _current;
  }

  /// Constant-time comparison so response timing does not leak the code.
  static bool verify(String? provided) =>
      RemoteSyncProtocol.pairingCodesMatch(_current, provided);

  /// Security default is `true`. The pref is only a temporary migration switch
  /// for older phone clients whose requests do not carry the pairing header.
  static bool get required => HivePrefUtil.getBool(_requiredPrefKey) ?? true;

  /// Pure authorization decision shared by both LAN services and unit tests.
  ///
  /// [headerCode] comes from `x-purelive-pairing`; [queryCode] is the `/ws`
  /// fallback because browser WebSocket constructors cannot set custom headers.
  /// Only read-only discovery endpoints and static SPA assets are exempt.
  static bool allows({
    required String method,
    required String path,
    String? headerCode,
    String? queryCode,
    bool? requiredOverride,
  }) {
    if (!(requiredOverride ?? required)) return true;
    if (method == 'GET' &&
        (path == RemoteSyncProtocol.apiStatus || path == apiVersion)) {
      return true;
    }
    if (!path.startsWith('/api/') && path != '/ws') return true;
    final provided = (headerCode ?? '').isNotEmpty ? headerCode : queryCode;
    return verify(provided);
  }
}
