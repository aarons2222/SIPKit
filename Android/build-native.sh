#!/bin/bash
# Build the shared Swift sources and the small Android platform adapter without Apple binary targets.
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd .. && pwd)"
sources="$root/Sources"
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to the NDK r30 directory}"
: "${SWIFT_ANDROID_SDK:?Set SWIFT_ANDROID_SDK to the swift-android directory of the configured SDK}"
compiler="${SWIFTC:-swiftc}"
sdk="$SWIFT_ANDROID_SDK"
ndk="$ANDROID_NDK_HOME"
test -d "$sdk/ndk-sysroot" || { echo "Run the Swift Android SDK's scripts/setup-android-sdk.sh first" >&2; exit 1; }
tools=("$ndk"/toolchains/llvm/prebuilt/*/bin)
export PATH="${tools[0]}:${ANDROID_HOME:-}/cmake/3.31.6/bin:$PATH"
unset SDKROOT
base="$PWD/build"
archive="$root/Vendor/opus-1.6.1.tar.gz"
mkdir -p "$base"
# Gradle tracks all native inputs and skips this task when nothing changed.
# Rebuild the whole Swift module set together, including after source deletions.
rm -rf "$base/jniLibs"
notices="$base/notices/sipkit"
mkdir -p "$notices"
cp "$root/LICENSE" "$notices/SIPKit.txt"
cp "$root/ThirdParty/Opus-LICENSE.txt" "$notices/Opus.txt"
cp "$ndk/NOTICE" "$notices/Android-NDK.txt"
swiftLicense="$(dirname "$(command -v "$compiler")")/../share/swift/LICENSE.txt"
if [ -f "$swiftLicense" ]; then cp "$swiftLicense" "$notices/Swift.txt"; fi
if [ ! -f "$base/opus-1.6.1/CMakeLists.txt" ]; then
    printf '%s  %s\n' 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1 "$archive" | shasum -a 256 -c -
    tar -xzf "$archive" -C "$base"
fi
for abi in ${SIPKIT_ABIS:-arm64-v8a x86_64}; do
    case "$abi" in
        arm64-v8a) arch=aarch64 ;;
        x86_64) arch=x86_64 ;;
        *) echo "Unsupported ABI $abi" >&2; exit 1 ;;
    esac
    build="$base/$abi"
    out="$base/jniLibs/$abi"
    mkdir -p "$build" "$out"
    # Reconfigure CMake and the Clang module cache when changing toolchains.
    config="$("$compiler" --version) $compiler $sdk $ndk $(cat "$ndk/source.properties")"
    if [[ ! -f "$build/toolchain" || "$(cat "$build/toolchain")" != "$config" ]]; then
        rm -rf "$build/opus" "$build/cache"
        echo "$config" > "$build/toolchain"
    fi
    cmake -G Ninja -S "$base/opus-1.6.1" -B "$build/opus" \
        -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-26 -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF
    cmake --build "$build/opus" --target opus -j 6
    opus="$base/opus-1.6.1/include"
    printf 'module COpus { header "%s/opus.h" export * }\n' "$opus" > "$build/module.modulemap"
    cc="${tools[0]}/${arch}-linux-android26-clang"
    "$cc" -O2 -fPIC -I"$opus" -I"$sources/OpusControl/include" -c "$sources/OpusControl/OpusControl.c" -o "$build/opus-control.o"
    common=(-target "$arch-unknown-linux-android26" -sdk "$sdk/ndk-sysroot" -static-stdlib
            -resource-dir "$sdk/swift-resources/usr/lib/swift_static-$arch" -module-cache-path "$build/cache"
            -swift-version 6 -package-name SIPKit -I "$build" -I "$PWD/native" -Xcc "-I$opus" -parse-as-library)
    compile() {
        local module=$1
        shift
        "$compiler" "${common[@]}" -O -whole-module-optimization -module-name "$module" \
          -emit-module -emit-module-path "$build/$module.swiftmodule" -emit-object -o "$build/$module.o" "$@"
    }
    compile SIPKit "$sources"/SIPKit/*.swift native/AndroidTransport.swift
    compile SIPKitMedia "$sources"/SIPKitMedia/*.swift
    compile SIPKitPhone "$sources"/SIPKitPhone/*.swift native/AndroidAudio.swift native/Bridge.swift
    "$cc" -O2 -Wall -Werror -fPIC -c native/platform.c -o "$build/platform.o"
    "$compiler" "${common[@]}" -emit-library -tools-directory "${tools[0]}" -Xclang-linker -fuse-ld=lld \
        -Xlinker -z -Xlinker max-page-size=16384 -Xlinker -z -Xlinker defs \
        -Xlinker --version-script="$PWD/native/exports.map" -Xlinker --gc-sections \
        -Xlinker -soname -Xlinker libsipkit.so -Xlinker --exclude-libs=ALL \
        "$build"/{SIPKit,SIPKitMedia,SIPKitPhone,platform,opus-control}.o "$build/opus/libopus.a" \
        -o "$out/libsipkit.so"
    llvm-strip --strip-unneeded "$out/libsipkit.so"
    cp "${tools[0]}/../sysroot/usr/lib/$arch-linux-android/libc++_shared.so" "$out/"
done
