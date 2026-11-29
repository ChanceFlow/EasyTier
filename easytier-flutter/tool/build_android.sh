#!/usr/bin/env bash
# Build the Flutter Android APK with the real Rust core (easytier-android-jni)
# running inside the dedicated `:vpn` service process.
#
# Prereqs:
#   * rustup target: aarch64-linux-android
#   * Android NDK r28 (ANDROID_NDK_HOME or ~/.local/share/android-ndk/28.2.13676358)
#   * protoc on PATH (with well-known includes in ../include or PROTOC_INCLUDE)
#   * libclang for bindgen (kcp-sys); LIBCLANG_PATH if not auto-discovered
#   * Flutter wrapper: bash /home/chance/Projects/.flutter-run.sh <dir> ...
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$APP_DIR/.." && pwd)"
NDK="${ANDROID_NDK_HOME:-${HOME}/.local/share/android-ndk/28.2.13676358}"
if [[ ! -d "$NDK" && -n "${ANDROID_SDK_ROOT:-}" ]]; then
  NDK="${ANDROID_SDK_ROOT}/ndk/28.2.13676358"
fi
FLUTTER_RUN="${FLUTTER_RUN:-/home/chance/Projects/.flutter-run.sh}"
ABI="arm64-v8a"
TARGET="aarch64-linux-android"
TRIPLE="aarch64-linux-android"
CLANG_ABI="aarch64-linux-android24"

TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
[[ -x "$TC/bin/$CLANG_ABI-clang" ]] || {
  echo "error: NDK clang not found under $TC (set ANDROID_NDK_HOME)" >&2; exit 2; }

export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
export CC_aarch64_linux_android="$TC/bin/$CLANG_ABI-clang"
export CXX_aarch64_linux_android="$TC/bin/$CLANG_ABI-clang++"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$TC/bin/$CLANG_ABI-clang"
export AR_aarch64_linux_android="$TC/bin/llvm-ar"
export LIBCLANG_PATH="${LIBCLANG_PATH:-/usr/lib/llvm-18/lib}"
export BINDGEN_EXTRA_CLANG_ARGS="--sysroot=$TC/sysroot --target=$CLANG_ABI -I$TC/lib/clang/19/include"
export PROTOC="${PROTOC:-protoc}"
if [[ -d "$HOME/.local/include" && -z "${PROTOC_INCLUDE:-}" ]]; then
  export PROTOC_INCLUDE="$HOME/.local/include"
fi

echo "==> building easytier-android-jni for $TARGET"
(cd "$REPO_DIR" && cargo build --release -p easytier-android-jni --target "$TARGET")

JNI_DIR="$APP_DIR/android/app/src/main/jniLibs/$ABI"
mkdir -p "$JNI_DIR"
cp "$REPO_DIR/target/$TRIPLE/release/libeasytier_android_jni.so" "$JNI_DIR/"
"$TC/bin/llvm-strip" "$JNI_DIR/libeasytier_android_jni.so"
rm -f "$JNI_DIR/libeasytier_ffi.so"

echo "==> building Flutter APK (arm64-v8a, :vpn JNI process)"
"$FLUTTER_RUN" "$APP_DIR" build apk --release \
  --target-platform android-arm64 \
  --dart-define=EASYTIER_USE_FFI=true

echo "==> done: $APP_DIR/build/app/outputs/flutter-apk/app-release.apk"
