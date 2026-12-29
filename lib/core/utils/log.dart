import 'dart:io';
import 'dart:async';

import 'package:logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:pure_live/app/bootstrap/app_path_manager.dart';
import 'package:pure_live/core/utils/date_time_utils.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pure_live/services/settings/settings.dart';

/// Application log.
///
/// Two independent sinks are supported: a bounded in-memory buffer that the LAN
/// remote reads, and an optional log file on the device. The file sink is what
/// makes a problem on a release build diagnosable, because a TV has no console
/// and the buffer is empty for users who never opened the remote.
class Log {
  /// Upper bound of the in-memory buffer; the oldest entries are dropped first
  /// so a long-running session cannot grow without limit.
  static const int maxDebugEntries = 2000;

  static final List<DebugLogModel> _allLogs = [];
  static LogFileWriter? _logFileWriter;
  static int _statusGeneration = 0;
  static int _nextSeq = 0;

  static List<DebugLogModel> get allLogs => List<DebugLogModel>.unmodifiable(_allLogs);

  static bool get fileLoggingEnabled => _logFileWriter != null;

  /// Monotonic cursor of the in-memory buffer; `0` when nothing was logged.
  static int get latestSeq => _nextSeq;

  /// Whether runtime messages should be buffered.
  ///
  /// Debug builds always buffer; a release build buffers only after the user
  /// turns local logging on, so the remote log page stays cheap by default.
  @visibleForTesting
  static bool shouldBufferRuntimeLog({required bool releaseMode, required bool localLoggingEnabled}) {
    return !releaseMode || localLoggingEnabled;
  }

  static bool get _localLoggingEnabled {
    try {
      return SettingsService.to.logState.storedEnableLog;
    } catch (_) {
      return false;
    }
  }

  static void clearAllDebugLogs() => _allLogs.clear();

  static void clearDebugLogs() => clearAllDebugLogs();

  static List<String> get formattedLogs {
    return _allLogs.map((log) {
      final timeStr = DateTimeUtils.timeFormat.format(log.datetime);
      return '[$timeStr] ${log.content}';
    }).toList();
  }

  /// Incremental, filtered view of the in-memory buffer for the LAN log page.
  ///
  /// Only entries with `seq > since` are returned, in ascending order. Caps
  /// [limit] to keep a long-running TV responsive; callers advance their cursor
  /// with the last returned `seq`.
  static List<Map<String, dynamic>> since(
    int since, {
    String? category,
    String? keyword,
    int limit = 500,
  }) {
    final cap = limit.clamp(1, 2000);
    final cat = (category ?? '').trim().toLowerCase();
    final key = (keyword ?? '').trim().toLowerCase();
    final out = <Map<String, dynamic>>[];
    for (final log in _allLogs) {
      if (log.seq <= since) continue;
      if (cat.isNotEmpty && cat != 'all' && log.category != cat) continue;
      if (key.isNotEmpty && !log.content.toLowerCase().contains(key)) continue;
      out.add({
        'seq': log.seq,
        'time': DateTimeUtils.timeFormat.format(log.datetime),
        'category': log.category,
        'level': _levelOf(log),
        'content': redact(log.content),
      });
      if (out.length >= cap) break;
    }
    return out;
  }

  static String _levelOf(DebugLogModel log) {
    if (log.color == Colors.red) return 'error';
    if (log.color == Colors.pink) return 'warning';
    if (log.color == Colors.orange) return 'debug';
    return 'info';
  }

  /// Masks credential-like values before logs leave the device over LAN.
  static String redact(String input) {
    var text = input;
    // Bearer first: otherwise the generic key rule consumes "Bearer" and leaves
    // the actual token behind in the redacted output.
    for (final pattern in <RegExp>[
      RegExp(r'(bearer)(\s+)[A-Za-z0-9._\-]+', caseSensitive: false),
      RegExp(r'(cookie|token|pwd|password|authorization|secret|pair)(\s*[:=]\s*)([^;\s,&"]+)', caseSensitive: false),
    ]) {
      text = text.replaceAllMapped(pattern, (match) => '${match.group(1)}${match.group(2)}***');
    }
    return text;
  }

  /// Starts or stops the log file sink.
  ///
  /// Returns whether the requested state is in effect; the caller shows the
  /// failure instead of leaving a switch that claims to be on.
  static Future<bool> setEnabled(bool enabled) async {
    final generation = ++_statusGeneration;
    await _closeActiveResources();
    if (generation != _statusGeneration) return false;
    if (!enabled) return true;

    final writer = LogFileWriter();
    if (!await writer.init()) {
      await writer.close();
      return false;
    }
    if (generation != _statusGeneration) {
      await writer.close();
      return false;
    }
    _logFileWriter = writer;
    await _writeHeaderInfoToMemory();
    return true;
  }

  /// Compatibility wrapper kept for callers that only toggle the log state.
  static Future<void> toggleLogEnable(bool enable) async {
    await setEnabled(enable);
  }

  static Future<void> init() async {
    await setEnabled(_localLoggingEnabled);
  }

  static void dispose() {
    _statusGeneration++;
    final writer = _logFileWriter;
    _logFileWriter = null;
    if (writer != null) unawaited(writer.close());
  }

  static Future<void> _closeActiveResources() async {
    final writer = _logFileWriter;
    _logFileWriter = null;
    if (writer != null) await writer.close();
  }

  static Future<bool> updateLogStatus() => setEnabled(_localLoggingEnabled);

  static void writeLog(Object content, [Level level = Level.info]) {
    final writer = _logFileWriter;
    if (writer == null) return;
    writer.write('[${level.name.toUpperCase()}] ${DateTimeUtils.timeFormat.format(DateTime.now())}: $content');
  }

  static Future<void> _writeHeaderInfoToMemory() async {
    for (final line in await headerLines()) {
      addDebugLog(line, Colors.blue);
    }
  }

  /// Session header shared by the in-memory buffer and the log file.
  static Future<List<String>> headerLines() async {
    final headerLines = <String>[];
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final deviceInfo = DeviceInfoPlugin();

      headerLines.add("=========================================================");
      headerLines.add("  ____  _   _ ____  _____   _     _____     _______ ");
      headerLines.add(" |  _ \\| | | |  _ \\| ____| | |   |_ _\\ \\   / / ____|");
      headerLines.add(" | |_) | | | | |_) |  _|   | |    | | \\ \\ / /|  _|  ");
      headerLines.add(" |  __/| |_| |  _ <| |___  | |___ | |  \\ V / | |___ ");
      headerLines.add(" |_|    \\___/|_| \\_\\_____| |_____|___|  \\_/  |_____|");
      headerLines.add("=========================================================");
      headerLines.add(" 🕒 Current Time : ${DateTime.now()}");
      headerLines.add(" 📱 Platform     : ${Platform.operatingSystem}");
      headerLines.add(" ⚙️ OS Version   : ${Platform.operatingSystemVersion}");
      headerLines.add(" 🌐 Locale       : ${Platform.localeName}");
      headerLines.add(" 📦 App Version  : v${packageInfo.version} (${packageInfo.buildNumber})");

      String model = "Unknown";
      if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        model = "${info.brand} ${info.model} (API ${info.version.sdkInt})";
      } else if (Platform.isIOS) {
        final info = await deviceInfo.iosInfo;
        model = "${info.name} ${info.systemVersion}";
      } else if (Platform.isLinux) {
        final info = await deviceInfo.linuxInfo;
        model = "${info.name} (${info.versionId})";
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        model = "${info.computerName} (macOS ${info.osRelease})";
      } else if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        model = "${info.computerName} (Build ${info.buildNumber})";
      }
      headerLines.add(" 💻 Device Model : $model");
      headerLines.add("=========================================================\n");
    } catch (e, stackTrace) {
      headerLines.add('Log header unavailable: $e\n$stackTrace');
    }
    return headerLines;
  }

  static void addDebugLog(String content, [Color? color, String category = 'general']) {
    _allLogs.add(DebugLogModel(DateTime.now(), content, color: color, seq: ++_nextSeq, category: category));
    final overflow = _allLogs.length - maxDebugEntries;
    if (overflow > 0) _allLogs.removeRange(0, overflow);
  }

  static final Logger logger = Logger(
    filter: ProductionFilter(),
    printer: PrettyPrinter(
      methodCount: 0,
      errorMethodCount: 8,
      lineLength: 120,
      colors: true,
      printEmojis: true,
      dateTimeFormat: DateTimeFormat.none,
    ),
    output: kReleaseMode ? _NullOutput() : ConsoleOutput(),
  );

  static void d(String message) {
    if (shouldBufferRuntimeLog(releaseMode: kReleaseMode, localLoggingEnabled: _localLoggingEnabled)) {
      addDebugLog(message, Colors.orange, 'debug');
    }
    if (!kReleaseMode) logger.d(message);
    if (fileLoggingEnabled) writeLog(message, Level.debug);
  }

  static void i(String message) {
    if (shouldBufferRuntimeLog(releaseMode: kReleaseMode, localLoggingEnabled: _localLoggingEnabled)) {
      addDebugLog(message, Colors.blue, 'info');
    }
    if (!kReleaseMode) logger.i(message);
    if (fileLoggingEnabled) writeLog(message, Level.info);
  }

  static void e(String message, StackTrace stackTrace) {
    if (shouldBufferRuntimeLog(releaseMode: kReleaseMode, localLoggingEnabled: _localLoggingEnabled)) {
      addDebugLog('$message\r\n\r\n$stackTrace', Colors.red, 'error');
    }
    if (!kReleaseMode) logger.e(message, stackTrace: stackTrace);
    if (fileLoggingEnabled) writeLog("$message\n$stackTrace", Level.error);
  }

  static void w(String message) {
    if (shouldBufferRuntimeLog(releaseMode: kReleaseMode, localLoggingEnabled: _localLoggingEnabled)) {
      addDebugLog(message, Colors.pink, 'warning');
    }
    if (!kReleaseMode) logger.w(message);
    if (fileLoggingEnabled) writeLog(message, Level.warning);
  }

  static void logPrint(dynamic obj) {
    final String content = obj.toString();
    if (shouldBufferRuntimeLog(releaseMode: kReleaseMode, localLoggingEnabled: _localLoggingEnabled)) {
      addDebugLog(content, Colors.red, 'error');
    }
    if (!kReleaseMode && kDebugMode) debugPrint(content);
    if (fileLoggingEnabled) writeLog(content, Level.info);
  }
}

class _NullOutput extends LogOutput {
  @override
  void output(OutputEvent event) {}
}

/// Appends runtime messages to one timestamped file per session.
class LogFileWriter {
  LogFileWriter() {
    String two(int value) => value.toString().padLeft(2, '0');
    final now = DateTime.now();
    _fileName =
        '${now.year}-${two(now.month)}-${two(now.day)}_${two(now.hour)}-${two(now.minute)}-${two(now.second)}.log';
  }

  late final String _fileName;
  IOSink? _fileWriter;
  bool _isInitialized = false;

  /// Directory the current session writes to, exposed so the settings page can
  /// tell the user where the file is.
  static Directory? lastLogDirectory;

  Future<bool> init() async {
    if (_isInitialized) return true;

    try {
      final logDir = await AppPathManager().logsDir;
      lastLogDirectory = logDir;
      final logFile = File('${logDir.path}${Platform.pathSeparator}$_fileName');
      _fileWriter = logFile.openWrite(mode: FileMode.append);
      _isInitialized = true;
      await _writeSystemInfo();
      return true;
    } catch (e, stackTrace) {
      debugPrint('Init log file failed: $e\n$stackTrace');
      return false;
    }
  }

  void write(String content) {
    if (!_isInitialized) return;
    _fileWriter?.write('$content\r\n');
  }

  Future<void> close() async {
    await _fileWriter?.flush();
    await _fileWriter?.close();
    _fileWriter = null;
    _isInitialized = false;
  }

  Future<void> _writeSystemInfo() async {
    try {
      for (final line in await Log.headerLines()) {
        _fileWriter?.write('$line\r\n');
      }
      await _fileWriter?.flush();
    } catch (e, stackTrace) {
      debugPrint('Write log header failed: $e\n$stackTrace');
    }
  }
}

class DebugLogModel {
  final String content;
  final DateTime datetime;
  final Color? color;
  final int seq;
  final String category;
  DebugLogModel(this.datetime, this.content, {this.color, this.seq = 0, this.category = 'general'});
}
