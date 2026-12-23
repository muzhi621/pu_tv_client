// dart:ffi binding for libsutv_bridge.so (or sutv_bridge.dll on Windows host).
//
// Copy into the Flutter client only when enabling Rust core integration.
// Existing IPTV / VOD / settings routes and remote-control handling stay intact.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';

final class SutvBuffer extends Struct {
  @Pointer<Uint8>()
  external Pointer<Uint8> ptr;

  @IntPtr()
  external int len;
}

typedef _CallNative = Int32 Function(
  Pointer<Char> op,
  Pointer<Char> inputJson,
  Pointer<SutvBuffer> out,
);
typedef _CallDart = int Function(
  Pointer<Char> op,
  Pointer<Char> inputJson,
  Pointer<SutvBuffer> out,
);
typedef _FreeNative = Void Function(SutvBuffer buf);
typedef _FreeDart = void Function(SutvBuffer buf);

class SutvBridge {
  SutvBridge._(this._lib);

  final DynamicLibrary _lib;
  late final _CallDart _call = _lib.lookupFunction<_CallNative, _CallDart>('sutv_call');
  late final _FreeDart _free = _lib.lookupFunction<_FreeNative, _FreeDart>('sutv_string_free');

  static SutvBridge? _instance;

  static SutvBridge? get instance => _instance ??= _open();

  static SutvBridge? _open() {
    final name = Platform.isAndroid
        ? 'libsutv_bridge.so'
        : Platform.isWindows
            ? 'sutv_bridge.dll'
            : 'libsutv_bridge.so';
    try {
      return SutvBridge._(DynamicLibrary.open(name));
    } on ArgumentError {
      return null;
    }
  }

  /// Returns decoded JSON on code 0; throws on contract/input errors.
  Object call(String op, Object inputJson) {
    final lib = instance ?? throw StateError('SutvBridge library not loaded');
    final cOp = op.toNativeUtf8();
    final cInput = jsonEncode(inputJson).toNativeUtf8();
    final out = calloc<SutvBuffer>();
    try {
      final code = lib._call(cOp.cast<Char>(), cInput.cast<Char>(), out);
      final buf = out.ref;
      final text = buf.ptr == nullptr
          ? ''
          : utf8.decode(buf.ptr.asTypedList(buf.len));
      if (buf.ptr != nullptr) lib._free(buf);
      final decoded = text.isEmpty ? null : jsonDecode(text);
      if (code != 0) {
        throw StateError('SutvBridge $op failed ($code): $decoded');
      }
      return decoded;
    } finally {
      calloc.free(out);
      calloc.free(cOp);
      calloc.free(cInput);
    }
  }
}
