#!/usr/bin/env bash
# Cross-compile libsutv_bridge.so (Rust core + JNI entry) for the two ABIs
# shipped by SUTV. Output goes into android/app/src/main/jniLibs/<abi>/ so
# Flutter/AGP packages it with the existing native libraries.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="$(cd "$SCRIPT_DIR/.." && pwd)"
CLIENT_ROOT="$(cd "$WORKSPACE/.." && pwd)"
JNI_LIBS="$CLIENT_ROOT/android/app/src/main/jniLibs"

ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$ANDROID_HOME" ]; then
  echo "ANDROID_HOME / ANDROID_SDK_ROOT is required" >&2
  exit 1
fi

NDK_DIR="${ANDROID_NDK_HOME:-}"
if [ -z "$NDK_DIR" ] && [ -d "$ANDROID_HOME/ndk" ]; then
  NDK_DIR="$(find "$ANDROID_HOME/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
fi
if [ -z "$NDK_DIR" ] || [ ! -d "$NDK_DIR" ]; then
  echo "Android NDK not found under $ANDROID_HOME/ndk (or ANDROID_NDK_HOME)" >&2
  exit 1
fi

case "$(uname -s)" in
  Linux) HOST_TAG="linux-x86_64" ;;
  Darwin)
    case "$(uname -m)" in
      arm64) HOST_TAG="darwin-aarch64" ;;
      *) HOST_TAG="darwin-x86_64" ;;
    esac
    ;;
  *) echo "Unsupported host OS for Android NDK build" >&2; exit 1 ;;
esac

TOOLCHAIN="$NDK_DIR/toolchains/llvm/prebuilt/$HOST_TAG/bin"
if [ ! -x "$TOOLCHAIN/aarch64-linux-android26-clang" ]; then
  echo "NDK clang not found at $TOOLCHAIN" >&2
  exit 1
fi

# Keep in sync with android/app/build.gradle.kts (minSdk = 26).
API=26
export PATH="$TOOLCHAIN:$PATH"
export AR_aarch64_linux_android="$TOOLCHAIN/llvm-ar"
export AR_armv7_linux_androideabi="$TOOLCHAIN/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$TOOLCHAIN/aarch64-linux-android$API-clang"
export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_LINKER="$TOOLCHAIN/armv7a-linux-androideabi$API-clang"

rustup target add aarch64-linux-android armv7-linux-androideabi

build_target() {
  local triple="$1"
  local abi="$2"
  echo "==> Building libsutv_bridge.so ($triple -> $abi)"
  cargo build --manifest-path "$WORKSPACE/Cargo.toml" \
    -p sutv_bridge --features jni --release --locked --target "$triple"
  local src="$WORKSPACE/target/$triple/release/libsutv_bridge.so"
  local dst="$JNI_LIBS/$abi/libsutv_bridge.so"
  if [ ! -s "$src" ]; then
    echo "Missing or empty output: $src" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$dst")"
  cp "$src" "$dst"
  ls -lh "$dst"
}

build_target aarch64-linux-android arm64-v8a
build_target armv7-linux-androideabi armeabi-v7a
echo "==> Android Rust bridge build complete"
