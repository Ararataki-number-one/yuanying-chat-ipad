# 元婴期院士 · PocketChat iPad

iPadOS 26 原生 SwiftUI 多环境指纹浏览器，内置 SymHost 三套实时主题（原装极简浅色 / 曜石深色 / 暖砂创作者）、iOS 26 Liquid Glass 胶囊栏与 iPad 三栏工作台，底层与 Android 版共享统一 Rust 核心内核（`pocket-core` / UniFFI），支持通过 `PCENV.v2` 加密环境包在 iPad 与 Android `2.5.0+` 之间安全迁移环境。

## 下载与安装（`.ipa`）

前往本仓库的 [Releases 页面](https://github.com/Ararataki-number-one/yuanying-chat-ipad/releases/latest) 直接在 iPad 上下载最新的 `PocketChat-iPad-*-arm64.ipa`（由 GitHub Actions `macos-26-intel` + Xcode 26 + Rust `aarch64-apple-ios` 云端构建，已内置完整 `PocketCore.xcframework` 且不含任何受限 Entitlements）：

- **巨魔商店（TrollStore）**：下载 `.ipa` 后通过共享菜单发送到 TrollStore 安装。
- **SideStore / AltStore / Sideloadly**：直接导入 `.ipa` 使用个人 Apple ID 签名安装。
- **证书自签工具（轻松签 / 全能签 / GBox / 爱思助手）**：导入 `.ipa` 用个人或企业证书签名安装。

> Android 手机 / 平板安装包（`.apk`）请前往主仓库 [yuanying-chat](https://github.com/Ararataki-number-one/yuanying-chat/releases/latest)。

## 应用更新与 SideStore 源

[一键添加 SideStore 更新源](sidestore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2FArarataki-number-one%2Fyuanying-chat-ipad%2Fmain%2Fapps.json) · [添加到 AltStore](altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2FArarataki-number-one%2Fyuanying-chat-ipad%2Fmain%2Fapps.json)

如果页面未能打开商店，请复制下方地址，在 SideStore 或 AltStore 的「源」中添加。

```text
https://raw.githubusercontent.com/Ararataki-number-one/yuanying-chat-ipad/main/apps.json
```

从 v1.0.1 起，打开「外观与设置」→「应用更新与 SideStore 源」即可检查更新、查看发布说明或用 SideStore 一键更新。使用 ESign（轻松签）或 Feather 时，可先下载 `.ipa` 再导入签名工具。应用启动时会静默检查更新，每 12 小时最多一次，手动检查不受限制。

## 目录结构

- `PocketChat-iPad/`：原生 SwiftUI Xcode 26 工程（支持带 Rust `PocketCore.xcframework` 全血模式，以及无 Rust 环境的开箱 Swift Fallback 模式）
- `pocket-core/`：统一 Rust 共享核心（订阅清洗与 Clash YAML 解析、确定性指纹与自检、Argon2id + AES-256-GCM `PCENV.v2`、RFC 6238 TOTP、62 条追踪拦截规则）
- `.github/workflows/build-ipa.yml`：在 `macos-26-intel` 上构建 Rust XCFramework、运行测试、打包并发布 `.ipa`，发布成功后由 `scripts/update-sidestore-source.py` 更新主分支的 `apps.json`

## 在 Mac 上本地源码构建

```bash
POCKET_CORE_DIR="$PWD/pocket-core" bash PocketChat-iPad/scripts/build-rust-xcframework.sh
open PocketChat-iPad/PocketChatIPad.xcodeproj
```
