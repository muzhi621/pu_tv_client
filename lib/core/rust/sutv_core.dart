import 'dart:convert';

import 'package:flutter/services.dart';

/// MethodChannel facade for the optional Rust core (`sutv-rust`).
///
/// Only pure business functions are exposed here; no existing UI, route or
/// remote-control flow depends on this channel. Callers should handle
/// [MissingPluginException] / [PlatformException] and keep the Dart path as
/// the source of truth until the Rust core is explicitly enabled.
class SutvCore {
  static const MethodChannel _channel = MethodChannel('pure_live/rust_core');

  /// Calls a Rust C ABI op and returns the decoded JSON object.
  static Future<Map<String, dynamic>> call(
    String op, [
    Object inputJson = const <String, dynamic>{},
  ]) async {
    final raw = await _channel.invokeMethod<String>('call', <String, Object>{
      'op': op,
      'inputJson': inputJson is String ? inputJson : jsonEncode(inputJson),
    });
    if (raw == null) {
      throw StateError('SutvCore returned null for $op');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw StateError('SutvCore returned a non-object for $op');
    }
    return decoded;
  }

  /// Read-only native status for the diagnostic bundle: whether
  /// `libsutv_bridge.so` loaded, build flavor, application id and the device's
  /// supported ABIs. Returns `loaded: false` when the channel is unavailable.
  static Future<Map<String, dynamic>> status() async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('status');
      if (raw == null) return const <String, dynamic>{'loaded': false};
      return raw.map((key, value) => MapEntry(key.toString(), value));
    } catch (_) {
      // Diagnostic status is strictly best-effort: a missing binding, plugin
      // or native library must never break the diagnostic bundle.
      return const <String, dynamic>{'loaded': false};
    }
  }
}
