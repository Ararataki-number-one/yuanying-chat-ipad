#!/usr/bin/env bash
# From anywhere: POCKET_CORE_DIR=/path/to/pocket-core bash scripts/build-rust-xcframework.sh
set -euo pipefail

mode="${1:-build}"
if [[ $# -gt 1 || ( $mode != build && $mode != --swift-only && $mode != --use-existing ) ]]; then
    echo 'Usage: bash scripts/build-rust-xcframework.sh [--swift-only | --use-existing]' >&2
    exit 64
fi
if [[ $(uname -s) != Darwin ]]; then
    echo '请在安装了完整 Xcode 的 Mac 上执行。' >&2
    exit 69
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
dest="$root/RustCore"
bundle=PocketCore.xcframework
variant=Package@swift-6.swift
files=(PocketCore.swift PocketCoreFFI.h PocketCoreFFI.modulemap)
if [[ $mode == build ]]; then
    core="${POCKET_CORE_DIR:-$root/../pocket-core}"
    if [[ ! -f "$core/scripts/build-ios-xcframework.sh" || ! -f "$core/Cargo.toml" ]]; then
        echo '未找到 pocket-core，请将 POCKET_CORE_DIR 指向包含 Cargo.toml 的仓库根目录。' >&2
        exit 66
    fi
    core="$(cd "$core" && pwd -P)"
    # Match both the application and the hosted test deployment target.
    IPHONEOS_DEPLOYMENT_TARGET=17.0 bash "$core/scripts/build-ios-xcframework.sh"
    binary="$core/dist/ios/$bundle"
    bindings="$core/bindings/swift"
elif [[ $mode == --use-existing ]]; then
    binary="$dest/$bundle"
    bindings="$dest"
fi

if [[ $mode != --swift-only ]]; then
    plutil -lint "$binary/Info.plist"
    for file in "${files[@]}"; do test -s "$bindings/$file"; done
    for slice in ios-arm64 ios-arm64_x86_64-simulator; do
        cmp "$binary/$slice/Headers/PocketCoreFFI.h" "$bindings/PocketCoreFFI.h"
        cmp "$binary/$slice/Headers/module.modulemap" "$bindings/PocketCoreFFI.modulemap"
    done
    xcrun lipo "$binary/ios-arm64/libpocket_core.a" -verify_arch arm64
    xcrun lipo "$binary/ios-arm64_x86_64-simulator/libpocket_core.a" -verify_arch arm64 x86_64
fi

# Stage on this volume. Keep any differing prior products and roll back on failure.
mkdir -p "$root/.build"
work="$(mktemp -d "$root/.build/pocket-sync.XXXXXXXX")"
mkdir "$work/new" "$work/previous"
publish=("$variant")
if [[ $mode == build ]]; then
    # A device/simulator-only XCFramework cannot link a native macOS swift test.
    # Reuse the debug Cargo dependencies built by cargo test for the host slice.
    target_dir="${CARGO_TARGET_DIR:-$core/target}"
    if [[ "$target_dir" != /* ]]; then target_dir="$core/$target_dir"; fi
    (cd "$core" && MACOSX_DEPLOYMENT_TARGET=13.0 cargo rustc --locked -p pocket-core \
        --lib --crate-type staticlib --target-dir "$target_dir")
    host="$target_dir/debug/libpocket_core.a"
    xcrun lipo "$host" -verify_arch "$(uname -m)"
    nm_out="$(xcrun nm -gU "$host" 2>/dev/null || true)"
    grep -Eq '[[:space:]]_sqlite3_open_v2$' <<< "$nm_out"
    device="$binary/ios-arm64"
    sim="$binary/ios-arm64_x86_64-simulator"
    xcodebuild -create-xcframework \
        -library "$device/libpocket_core.a" -headers "$device/Headers" \
        -library "$sim/libpocket_core.a" -headers "$sim/Headers" \
        -library "$host" -headers "$device/Headers" \
        -output "$work/new/$bundle"
    binary="$work/new/$bundle"
    plutil -lint "$binary/Info.plist"
    test -s "$binary/macos-$(uname -m)/libpocket_core.a"
    for file in "${files[@]}"; do cp "$bindings/$file" "$work/new/"; done
    publish=("${files[@]}" "$bundle" "$variant")
elif [[ $mode == --swift-only ]]; then
    publish=("$bundle" "$variant")
fi

if [[ $mode != --swift-only ]]; then
    # SwiftPM caches evaluated manifests by content. Give the local Rust build a
    # distinct cache key without modifying tracked files or clearing global caches.
    cp "$dest/Package.swift" "$work/new/$variant"
    digest="$(shasum -a 256 "$bindings/PocketCore.swift" "$binary"/*/libpocket_core.a |
        awk '{print $1}' | shasum -a 256 | awk '{print $1}')"
    printf '\n// Local PocketCore build %s\n' "$digest" >> "$work/new/$variant"
fi

rollback() {
    echo "同步失败，正在还原原文件。构建缓存：$work" >&2
    for file in "${publish[@]}"; do
        if [[ -f "$work/$file.installed" ]]; then mv "$dest/$file" "$work/new/"; fi
        if [[ -e "$work/previous/$file" || -L "$work/previous/$file" ]]; then
            mv "$work/previous/$file" "$dest/"
        fi
    done
}
trap rollback EXIT
for file in "${publish[@]}"; do
    if [[ -e "$dest/$file" || -L "$dest/$file" ]]; then
        if [[ -e "$work/new/$file" ]] && diff -qr "$dest/$file" "$work/new/$file" >/dev/null; then
            continue
        fi
        mv "$dest/$file" "$work/previous/"
    fi
    if [[ -e "$work/new/$file" ]]; then
        mv "$work/new/$file" "$dest/"
        touch "$work/$file.installed"
    fi
done

xcrun swift package --package-path "$dest" describe --type json > "$work/graph.json"
if [[ $mode == --swift-only ]]; then
    if grep -q '"PocketCoreFFI"' "$work/graph.json"; then exit 1; fi
    echo 'Swift Fallback'
else
    grep -q '"PocketCoreFFI"' "$work/graph.json"
    echo "Rust Core (UniFFI): $dest/$bundle"
fi
trap - EXIT
if ! rmdir "$work/previous" 2>/dev/null; then echo "Previous products: $work/previous"; fi
rm -rf -- "$work/new"
echo '请重新打开 PocketChatIPad.xcodeproj 并运行 bash scripts/verify-mac.sh。'
