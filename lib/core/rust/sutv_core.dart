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
}
