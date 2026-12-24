#!/bin/bash
# Usage: bash scripts/verify-mac.sh [simulator-UDID]
# Select the intended Xcode with DEVELOPER_DIR when multiple versions are installed.
set -euo pipefail

if [[ $# -gt 1 ]]; then
    echo '用法：bash scripts/verify-mac.sh [模拟器 UDID]' >&2
    exit 64
fi
if [[ $(uname -s) != Darwin ]]; then
    echo '请在安装了完整 Xcode 的 Mac 上执行。' >&2
    exit 69
fi

cd "$(dirname "$0")/.."
project=PocketChatIPad.xcodeproj
scheme=PocketChatIPad
simulator="${1:-${SIMULATOR_UDID:-}}"
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
xcrun --sdk iphonesimulator --show-sdk-version

if [[ -n $simulator ]]; then
    uuid='^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'
    if [[ ! $simulator =~ $uuid ]] ||
       ! xcrun simctl list devices available | grep -Fi "($simulator)" >/dev/null; then
        echo '未找到该模拟器。请用 xcrun simctl list devices available 查看本机可用的 iOS 模拟器。' >&2
        exit 64
    fi
fi

echo '检查工程和属性列表'
plutil -lint "$project/project.pbxproj"
plutil -lint "$scheme/Info.plist"
plutil -lint "$scheme/$scheme.entitlements"
plutil -lint "$scheme/Resources/PrivacyInfo.xcprivacy"
xcrun swiftc -parse RustCore/PocketCore.swift
xcodebuild -list -project "$project"

bundle=RustCore/PocketCore.xcframework
if [[ -d $bundle ]]; then
    expected=POCKET_EXPECT_RUST
    echo '检查 Rust Core (UniFFI) 静态库和绑定'
    plutil -lint "$bundle/Info.plist"
    xcrun lipo "$bundle/ios-arm64/libpocket_core.a" -verify_arch arm64
    xcrun lipo "$bundle/ios-arm64_x86_64-simulator/libpocket_core.a" -verify_arch arm64 x86_64
    for slice in ios-arm64 ios-arm64_x86_64-simulator; do
        cmp "$bundle/$slice/Headers/PocketCoreFFI.h" RustCore/PocketCoreFFI.h
        cmp "$bundle/$slice/Headers/module.modulemap" RustCore/PocketCoreFFI.modulemap
    done
else
    expected=POCKET_EXPECT_SWIFT
    echo '检查 Swift Fallback 工程'
fi

host_engine=POCKET_EXPECT_SWIFT
if compgen -G "$bundle/macos-*/libpocket_core.a" >/dev/null; then
    host_engine=POCKET_EXPECT_RUST
fi
echo "运行 macOS Swift Package 核心测试（$host_engine）"
xcrun swift test -Xswiftc -warnings-as-errors -Xswiftc "-D$host_engine"

common=(
    -project "$project"
    -scheme "$scheme"
    -derivedDataPath "$PWD/DerivedData/Verification/$expected"
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=\$(inherited) $expected"
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
    GCC_TREAT_WARNINGS_AS_ERRORS=YES
)
unsigned=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
echo '编译通用模拟器 Debug 应用与测试包（不签名）'
xcodebuild "${common[@]}" "${unsigned[@]}" \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    ONLY_ACTIVE_ARCH=NO build-for-testing

echo '编译通用 iOS 设备 Release 应用（不签名）'
xcodebuild "${common[@]}" "${unsigned[@]}" \
    -configuration Release -destination 'generic/platform=iOS' build

if [[ -n $simulator ]]; then
    # The simulator uses Xcode's local signing defaults. No developer team is required.
    echo '运行模拟器宿主应用测试'
    xcodebuild "${common[@]}" \
        -configuration Debug -destination "platform=iOS Simulator,id=$simulator" test
else
    echo '未指定模拟器 UDID，已跳过宿主应用测试。'
fi
if [[ $expected == POCKET_EXPECT_RUST ]]; then
    # Rebuild from a separate, binary-free source tree. Never move the active
    # framework, change the user's scheme or clear shared DerivedData.
    echo '在独立目录内复验无 Rust 的应用、测试包和设备归档配置'
    workspace="$(mktemp -d "$PWD/DerivedData/verify-swift.XXXXXXXX")"
    trap 'rm -rf -- "$workspace"' EXIT
    scratch="$workspace/PocketChat-iPad"
    cp ../apps.json "$workspace/"
    mkdir -p "$scratch/$project" "$scratch/RustCore" "$scratch/scripts"
    cp -R "$project/project.pbxproj" "$project/xcshareddata" "$scratch/$project/"
    cp -R "$scheme" Tests Package.swift "$scratch/"
    cp -R RustCore/{CArgon2,Package.swift,PocketCore.swift,PocketCoreFFI.h,PocketCoreFFI.modulemap} "$scratch/RustCore/"
    cp scripts/verify-mac.sh "$scratch/scripts/"
    bash "$scratch/scripts/verify-mac.sh" "$@"
fi
echo '本次指定的检查均已通过。'
