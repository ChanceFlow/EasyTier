#!/usr/bin/env bash
# Build the Flutter Android APK with the real Rust core (easytier-android-jni)
# running inside the dedicated `:vpn` service process.
#
# Usage:
#   tool/build_android.sh             # arm64-v8a release APK (default)
#   tool/build_android.sh --all-abis  # arm64-v8a + armeabi-v7a + x86_64 fat APK
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$APP_DIR/.." && pwd)"
NDK="${ANDROID_NDK_HOME:-${HOME}/.local/share/android-ndk/28.2.13676358}"
if [[ ! -d "$NDK" && -n "${ANDROID_SDK_ROOT:-}" ]]; then
  NDK="${ANDROID_SDK_ROOT}/ndk/28.2.13676358"
fi
FLUTTER_RUN="${FLUTTER_RUN:-/home/chance/Projects/.flutter-run.sh}"

ALL_ABIS=false
for arg in "$@"; do
  case "$arg" in
    --all-abis) ALL_ABIS=true ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
[[ -x "$TC/bin/aarch64-linux-android24-clang" ]] || {
  echo "error: NDK clang not found under $TC (set ANDROID_NDK_HOME)" >&2; exit 2; }

export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
export LIBCLANG_PATH="${LIBCLANG_PATH:-/usr/lib/llvm-18/lib}"
export PROTOC="${PROTOC:-protoc}"
if [[ -d "$HOME/.local/include" && -z "${PROTOC_INCLUDE:-}" ]]; then
  export PROTOC_INCLUDE="$HOME/.local/include"
fi

build_abi() {
  local abi="$1" target="$2" clang_prefix="$3" upper="$4"
  export "CC_${target//-/_}=$TC/bin/${clang_prefix}24-clang"
  export "CXX_${target//-/_}=$TC/bin/${clang_prefix}24-clang++"
  export "CARGO_TARGET_${upper}_LINKER=$TC/bin/${clang_prefix}24-clang"
  export "AR_${target//-/_}=$TC/bin/llvm-ar"
  export "BINDGEN_EXTRA_CLANG_ARGS_${target//-/_}=--sysroot=$TC/sysroot --target=${clang_prefix}24 -I$TC/lib/clang/19/include"

  echo "==> building easytier-android-jni for $abi ($target)"
  (cd "$REPO_DIR" && cargo build --release -p easytier-android-jni --target "$target")

  local jni_dir="$APP_DIR/android/app/src/main/jniLibs/$abi"
  mkdir -p "$jni_dir"
  cp "$REPO_DIR/target/$target/release/libeasytier_android_jni.so" "$jni_dir/"
  "$TC/bin/llvm-strip" "$jni_dir/libeasytier_android_jni.so"
  rm -f "$jni_dir/libeasytier_ffi.so"
}

build_abi "arm64-v8a" "aarch64-linux-android" "aarch64-linux-android" "AARCH64_LINUX_ANDROID"

if [[ "$ALL_ABIS" == "true" ]]; then
  build_abi "armeabi-v7a" "armv7-linux-androideabi" "armv7a-linux-androideabi" "ARMV7_LINUX_ANDROIDEABI"
  build_abi "x86_64" "x86_64-linux-android" "x86_64-linux-android" "X86_64_LINUX_ANDROID"
  echo "==> building Flutter multi-ABI APK (:vpn JNI process)"
  "$FLUTTER_RUN" "$APP_DIR" build apk --release \
    --target-platform android-arm,android-arm64,android-x64 \
    --dart-define=EASYTIER_USE_FFI=true
else
  echo "==> building Flutter APK (arm64-v8a, :vpn JNI process)"
  "$FLUTTER_RUN" "$APP_DIR" build apk --release \
    --target-platform android-arm64 \
    --dart-define=EASYTIER_USE_FFI=true
fi

echo "==> done: $APP_DIR/build/app/outputs/flutter-apk/app-release.apk"
