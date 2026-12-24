#!/usr/bin/env bash
# macOS + full Xcode. Run from any directory with bash.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$(pwd -P)"

if [[ "$(uname -s)" != Darwin ]]; then
    echo "PocketCore.xcframework requires macOS and Xcode." >&2
    exit 1
fi

deployment="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}"
target_dir="${CARGO_TARGET_DIR:-$root/target}"
if [[ "$target_dir" != /* ]]; then target_dir="$root/$target_dir"; fi
device_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
simulator_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios

build_archive() {
    local triple="$1" sdk="$2" sdk_path="$3" suffix="${1//-/_}"
    local compiler archiver
    compiler="$(xcrun --sdk "$sdk" --find clang)"
    archiver="$(xcrun --sdk "$sdk" --find ar)"
    # cc-rs derives the clang target and -isysroot for ring and bundled SQLite.
    # Set both spellings so inherited target overrides cannot select a different SDK.
    test -d "$sdk_path" && test -x "$compiler" && test -x "$archiver" || return 1
    env "CC_$triple=$compiler" "AR_$triple=$archiver" \
        "CC_$suffix=$compiler" "AR_$suffix=$archiver" SDKROOT="$sdk_path" \
        IPHONEOS_DEPLOYMENT_TARGET="$deployment" \
        cargo rustc --locked --release -p pocket-core --lib --crate-type staticlib \
            --target "$triple" --target-dir "$target_dir"
    local archive="$target_dir/$triple/release/libpocket_core.a"
    test -s "$archive"
    # Require a definition in each slice, not an unresolved reference to system SQLite.
    # Ignore Apple nm stderr/exit on newer Rust LLVM bitcode members (e.g. compiler_builtins).
    local nm_out
    nm_out="$(xcrun nm -gU "$archive" 2>/dev/null || true)"
    grep -Eq '[[:space:]]_sqlite3_open_v2$' <<< "$nm_out"
}

build_archive aarch64-apple-ios iphoneos "$device_sdk"
build_archive aarch64-apple-ios-sim iphonesimulator "$simulator_sdk"
build_archive x86_64-apple-ios iphonesimulator "$simulator_sdk"

mkdir -p "$root/target" "$root/dist/ios" "$root/bindings/swift"
stage="$(mktemp -d "$root/target/pocket-ios.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
device="$target_dir/aarch64-apple-ios/release/libpocket_core.a"
simulator="$stage/libpocket_core.a"
headers="$stage/Headers"
swift="$stage/swift"
bundle="$stage/PocketCore.xcframework"
mkdir "$headers" "$swift"

# Only simulator architectures share a Mach-O universal archive.
xcrun lipo -create \
    "$target_dir/aarch64-apple-ios-sim/release/libpocket_core.a" \
    "$target_dir/x86_64-apple-ios/release/libpocket_core.a" -output "$simulator"
xcrun lipo "$device" -verify_arch arm64
xcrun lipo "$simulator" -verify_arch arm64 x86_64

cargo run --locked -p uniffi-bindgen --target-dir "$target_dir" -- \
    generate --language swift --config uniffi.toml --no-format \
    --out-dir "$swift" "$device"
files=(PocketCore.swift PocketCoreFFI.h PocketCoreFFI.modulemap)
for file in "${files[@]}"; do
    test -s "$swift/$file"
done
# Match the Windows generator's comment and whitespace cleanup.
for file in PocketCore.swift PocketCoreFFI.h; do
    awk '/^\/\/ See https:/ {next} {sub(/[[:space:]]+$/, "")}
         !length {blanks++; next} {while(blanks>0){print ""; blanks--} print}' \
        "$swift/$file" > "$stage/sanitized"
    mv "$stage/sanitized" "$swift/$file"
done
cp "$swift/PocketCoreFFI.h" "$headers/"
cp "$swift/PocketCoreFFI.modulemap" "$headers/module.modulemap"

xcodebuild -create-xcframework \
    -library "$device" -headers "$headers" \
    -library "$simulator" -headers "$headers" \
    -output "$bundle"
plutil -lint "$bundle/Info.plist"
test -d "$bundle/ios-arm64"
test -d "$bundle/ios-arm64_x86_64-simulator"
for slice in "$bundle"/ios-*; do
    test -s "$slice/libpocket_core.a"
    test -s "$slice/Headers/PocketCoreFFI.h"
    test -s "$slice/Headers/module.modulemap"
done
xcrun --sdk iphoneos swiftc -typecheck -module-name PocketCore \
    -target "arm64-apple-ios$deployment" -sdk "$device_sdk" \
    -I "$bundle/ios-arm64/Headers" "$swift/PocketCore.swift"

# Optionally exercise the same generated bridge and Apple's real rule compiler on macOS.
if [[ "${POCKET_TEST_WEBKIT:-0}" == 1 ]]; then
    cargo build --locked -p pocket-core --target-dir "$target_dir"
    xcrun --sdk macosx swiftc -parse-as-library -I "$headers" \
        "$swift/PocketCore.swift" "$root/tests/WebKitSmoke.swift" \
        -L "$target_dir/debug" -lpocket_core -Xlinker -rpath -Xlinker "$target_dir/debug" \
        -o "$stage/webkit-smoke"
    "$stage/webkit-smoke"
fi

# Publish only verified products. Keep prior, differing files in the build cache.
output="$root/dist/ios/PocketCore.xcframework"
backup="$(mktemp -d "$root/target/previous-ios.XXXXXXXX")"
for file in "${files[@]}"; do
    dest="$root/bindings/swift/$file"
    if ! cmp -s "$swift/$file" "$dest"; then
        if [[ -e "$dest" || -L "$dest" ]]; then mv "$dest" "$backup/"; fi
        mv "$swift/$file" "$dest"
    fi
done
if ! diff -qr "$bundle" "$output" >/dev/null 2>&1; then
    if [[ -e "$output" || -L "$output" ]]; then mv "$output" "$backup/"; fi
    mv "$bundle" "$output"
fi
if ! rmdir "$backup" 2>/dev/null; then echo "Previous products: $backup"; fi
echo "Built $output and $root/bindings/swift/PocketCore.swift"
