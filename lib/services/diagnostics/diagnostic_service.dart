import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pure_live/app/bootstrap/boot_trace.dart';
import 'package:pure_live/core/rust/sutv_core.dart';
import 'package:pure_live/core/utils/log.dart';
import 'package:pure_live/services/remote_config/remote_config_store.dart';

/// Builds one redacted text bundle that answers the recurring TV failure
/// questions: wrong ABI, missing `boot_trace.log`, native library load failure,
/// renderer flavor and the delivered config revision.
///
/// The bundle is only generated on an explicit user action over the authenticated
/// LAN remote; credential-like values are masked with [Log.redact].
class DiagnosticService {
  DiagnosticService._();

  static const int _bootTraceTailLines = 60;
  static const int _logTailEntries = 500;

  static Future<String> buildBundle() async {
    final lines = <String>[];
    String version = 'n/a';
    String buildNumber = 'n/a';
    try {
      final info = await PackageInfo.fromPlatform();
      version = info.version;
      buildNumber = info.buildNumber;
    } catch (error) {
      lines.add('packageInfoError: $error');
    }
    final status = await SutvCore.status();
    final abis = status['supportedAbis'];
    final bootPath = BootTrace.path;
    final bootFile = bootPath == null ? null : File(bootPath);
    final bootExists = bootFile != null && bootFile.existsSync();
    final logDir = LogFileWriter.lastLogDirectory?.path ?? '';

    lines
      ..add('SUTV Diagnostic Bundle')
      ..add('generated: ${DateTime.now().toIso8601String()}')
      ..add('')
      ..add('--- Device & Build ---')
      ..add('appVersion: $version ($buildNumber)')
      ..add('applicationId: ${status['applicationId'] ?? 'n/a'}')
      ..add('flavor: ${status['flavor'] ?? 'n/a'}')
      ..add('platform: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}')
      ..add('supportedAbis: ${abis is List ? abis.join(', ') : 'n/a'}')
      ..add('rustBridgeLoaded: ${status['loaded'] == true}')
      ..add('deviceSummary: ${Log.redact(BootTrace.deviceSummary ?? 'n/a')}');

    try {
      final android = await DeviceInfoPlugin().androidInfo;
      lines
        ..add('androidModel: ${android.brand} ${android.model}')
        ..add('androidSdk: ${android.version.sdkInt}');
    } catch (error) {
      lines.add('androidInfo: unavailable ($error)');
    }

    lines
      ..add('')
      ..add('--- Boot Trace ---')
      ..add('path: ${bootPath ?? 'n/a'}')
      ..add('exists: $bootExists')
      ..add('okSteps: ${BootTrace.okSteps}')
      ..add('failedSteps: ${BootTrace.failedSteps}');
    if (bootExists) {
      try {
        final trace = await bootFile!.readAsLines();
        final tail = trace.length > _bootTraceTailLines
            ? trace.sublist(trace.length - _bootTraceTailLines)
            : trace;
        lines
          ..add('tail:')
          ..addAll(tail.map(Log.redact));
      } catch (error) {
        lines.add('bootTraceReadError: $error');
      }
    }

    lines
      ..add('')
      ..add('--- Runtime ---')
      ..add('logDir: $logDir')
      ..add('fileLoggingEnabled: ${Log.fileLoggingEnabled}')
      ..add('bufferedEntries: ${Log.allLogs.length}')
      ..add('latestSeq: ${Log.latestSeq}')
      ..add('configRevision: ${RemoteConfigStore.revision}')
      ..add('')
      ..add('--- Recent Logs (redacted) ---');
    final start = Log.latestSeq - _logTailEntries;
    for (final entry in Log.since(start, limit: _logTailEntries)) {
      lines.add('[${entry['time']}] [${entry['category']}] ${entry['content']}');
    }
    return lines.join('\n');
  }
}
