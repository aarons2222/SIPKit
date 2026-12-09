#!/bin/bash
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
version=1.6.1
checksum=6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
vendor="$root/Vendor"
archive="$vendor/opus-$version.tar.gz"
build_base="${SIPKIT_OPUS_BUILD_DIR:-$HOME/Library/Caches/SIPKit/opus-$version}"
mkdir -p "$vendor" "$root/Artifacts" "$build_base"
build_base="$(cd -- "$build_base" && pwd -P)"
source_dir="$build_base/opus-$version"
if ! mkdir "$build_base/.build-lock" 2>/dev/null; then
  echo "Another Opus build owns $build_base/.build-lock" >&2
  exit 1
fi
trap 'rmdir "$build_base/.build-lock"' EXIT
if [[ ! -f "$archive" ]]; then
  curl --fail --location --connect-timeout 15 --max-time 180 \
    "https://downloads.xiph.org/releases/opus/opus-$version.tar.gz" -o "$archive.partial"
  printf '%s  %s\n' "$checksum" "$archive.partial" | shasum -a 256 -c -
  mv -- "$archive.partial" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -
if [[ ! -d "$source_dir" ]]; then tar -xzf "$archive" -C "$build_base"; fi
build_slice() {
  local name=$1 sdk=$2 arch=$3 target=$4
  local dir="$build_base/build-$name" sdk_path compiler
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  compiler="$(xcrun --sdk "$sdk" --find clang)"
  mkdir -p "$dir"
  (
    cd "$dir"
    CC="$compiler" CFLAGS="-O2 -DNDEBUG -fvisibility=hidden -ffile-prefix-map=$build_base=. -target $target -isysroot $sdk_path" \
      "$source_dir/configure" --build="$("$source_dir/config.guess")" --host="$arch-apple-darwin" \
      --prefix="$dir/install" --disable-shared --enable-static --disable-dependency-tracking \
      --disable-doc --disable-extra-programs --disable-asm --disable-intrinsics \
      --disable-rtcd --disable-deep-plc --disable-dred --disable-osce || exit 1
    # Existing objects may embed source paths or compiler flags from a previous build.
    make clean || exit 1
    make -j "${OPUS_BUILD_JOBS:-2}" || exit 1
    make install || exit 1
    cat > "$dir/install/include/opus/module.modulemap" <<'MODULE'
module COpus {
    header "opus.h"
    export *
}
MODULE
  ) > "$dir/build.log" 2>&1 || { tail -60 "$dir/build.log"; return 1; }
  echo "Built Opus $version: $name"
}
build_slice macos-arm64 macosx arm64 arm64-apple-macos14.0 & mac_pid=$!
build_slice ios-arm64 iphoneos arm64 arm64-apple-ios18.0 & ios_pid=$!
build_slice simulator-arm64 iphonesimulator arm64 arm64-apple-ios18.0-simulator & sim_pid=$!
build_slice simulator-x86_64 iphonesimulator x86_64 x86_64-apple-ios18.0-simulator & intel_pid=$!
failed=0
for build_pid in "$mac_pid" "$ios_pid" "$sim_pid" "$intel_pid"; do
  if ! wait "$build_pid"; then failed=1; fi
done
if [[ "$failed" != 0 ]]; then exit 1; fi
mkdir -p "$build_base/simulator"
lipo -create "$build_base/build-simulator-arm64/install/lib/libopus.a" \
  "$build_base/build-simulator-x86_64/install/lib/libopus.a" -output "$build_base/simulator/libopus.a"
# Build in a staging directory so a failed xcodebuild cannot remove the working codec.
staging="$build_base/Opus.staging.xcframework"
backup="$build_base/Opus.previous.xcframework"
if [[ -d "$staging" ]]; then rm -r -- "$staging"; fi
xcodebuild -create-xcframework \
  -library "$build_base/build-macos-arm64/install/lib/libopus.a" -headers "$build_base/build-macos-arm64/install/include/opus" \
  -library "$build_base/build-ios-arm64/install/lib/libopus.a" -headers "$build_base/build-ios-arm64/install/include/opus" \
  -library "$build_base/simulator/libopus.a" -headers "$build_base/build-simulator-arm64/install/include/opus" \
  -output "$staging"
if [[ -d "$backup" ]]; then rm -r -- "$backup"; fi
if [[ -d "$root/Artifacts/Opus.xcframework" ]]; then mv -- "$root/Artifacts/Opus.xcframework" "$backup"; fi
if ! mv -- "$staging" "$root/Artifacts/Opus.xcframework"; then
  if [[ -d "$backup" ]]; then mv -- "$backup" "$root/Artifacts/Opus.xcframework"; fi
  exit 1
fi
if [[ -d "$backup" ]]; then rm -r -- "$backup"; fi
mkdir -p "$root/ThirdParty"
cp "$source_dir/COPYING" "$root/ThirdParty/Opus-LICENSE.txt"
printf 'libopus %s\nSource SHA-256: %s\n' "$version" "$checksum" > "$root/ThirdParty/Opus-VERSION.txt"
