# PocketChat · pocket-core

Android 和 iPadOS 26 共用一份 Rust 内核。v0.2.0 提供 8 个模块、31 个同步 UniFFI 函数和 23 个直连 JNI 方法。通过 `core_version()` 或 `nativeVersion()` 读取版本和模块列表。记忆库写入调用方指定的 SQLite 文件。订阅下载、数据库操作、口令派生、文件处理和大批 Cookie 转换应放在后台线程。

| 目录 | 交付内容 |
| --- | --- |
| `dist/android/{arm64-v8a,x86_64}/` | API 26 的 `libpocket_core.so`，两个 ABI 均检查全部 `PT_LOAD` |
| `bindings/kotlin/com/pocketchat/core/` | Kotlin 绑定，通过 JNA 的 JNI 桥调用 Rust C ABI |
| `bindings/swift/` | `PocketCore.swift`、`PocketCoreFFI.h`、`PocketCoreFFI.modulemap` |
| `tools/uniffi-bindgen/` | 与内核共用 `Cargo.lock` 的宿主机 CLI |
| `scripts/` | Windows 构建及环境配置、macOS XCFramework 构建与校验 |

## Windows 一键构建

在仓库根目录运行。需要 rustup、Cargo、NDK r27c 和两个 Android target。脚本依次查找 `ANDROID_NDK_HOME`、`ANDROID_NDK_ROOT`、Android SDK 的 `ndk/27.2.12479018` 以及本机 PocketChat 工具链。也可直接传 `-NdkRoot`。Windows GNU 主机编译内置 SQLite 需要 MinGW-w64 头文件。已有 GCC 的主机可直接使用。仅有 NDK Clang 时，将 `MINGW64_INCLUDE` 指向包含 `_mingw.h` 和 `pthread_time.h` 的目录，或先运行一次 `powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\install-windows-headers.ps1`。脚本校验两个 MSYS2 包的 SHA-256，仅将头文件解压到 `target/host-tools`，清空该目录后需重装。

```powershell
rustup target add aarch64-linux-android x86_64-linux-android
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\build-android.ps1 -Test -IncludeSwift
```

默认构建两个 Android 库和 Kotlin 绑定。`-Test` 先运行主机测试，`-IncludeSwift` 还从同一份 ARM64 元数据生成 Swift。`RemoteSigned` 仅作用于该 PowerShell 进程。生成器会清除上游模板注释中的外部问题链接。

`.cargo/config.toml` 为两个 Android target 传递 `-C link-arg=-Wl,-z,max-page-size=16384`。脚本为 ring 配置 NDK Clang、API 26 目标和 llvm-ar，使用 llvm-readelf 核对 ELF64、架构、共享对象、每个加载段的 `p_align` 与偏移同余性，再用 llvm-nm 比对两端符号和生成文件。Windows GNU 主机使用 Rust LLD、NDK 的 llvm-dlltool 与系统 TLS。移动端使用 reqwest、rustls、ring 和 WebPKI 根证书。无需另装 NASM、Perl 或 CMake。

在允许运行本地脚本的 PowerShell 中可分步调试。先点加载环境脚本，尤其是仅安装了 rustup 自带 MinGW 链接器的主机。

```powershell
. .\scripts\windows-env.ps1
cargo test
cargo build --release --target aarch64-linux-android
cargo fmt --all -- --check
cargo clippy --locked --all-targets -- -D warnings
node tests/fingerprint-js.cjs
```

`tests/BindingSmoke.kt` 可在桌面 JVM 做额外验证。点加载环境脚本并运行 `cargo build --locked --release` 生成宿主库后，把该文件与生成的 `pocket_core.kt` 一起编译，类路径包括 Kotlin 标准库和 JNA。运行 `BindingSmokeKt` 时令 `jna.library.path` 指向绝对路径 `target/release`，会调用 31 个接口并测量一万次匹配的耗时。

## PocketChat Android 直连 JNI

Android 应用只需复制 `dist/android/` 下的两个 ABI 目录到 `app/src/main/jniLibs/`，通过 `System.loadLibrary("pocket_core")` 加载库。`local.pocketchat.PocketRustCore` 的 23 个静态 native 方法返回 JSON 字符串，成功时读取 `data`，失败时读取不含输入内容的 `error`。保留类和原生方法名，避免混淆破坏 JNI 符号匹配。此路径无需 JNA、Kotlin 绑定或额外 AAR。脚本会分别检查两个 ABI 的 31 个 UniFFI 函数和 23 个 JNI 方法名。

所有 Java 声明和调用示例见 [PocketRustCore.java](tests/PocketRustCore.java)。可选的环境、类型和地区参数传 `null`，DNS 服务器列表传 JSON 字符串数组。为保持 23 个方法的约定，两个方法按输入区分操作。

| 方法 | 输入与返回的 data |
| --- | --- |
| `nativePlanZipReuse(path, manifest)` | 清单数组返回复用计划，`null` 返回文件的 SHA-256 小写十六进制串 |
| `nativeFilterCookiesForUrl(input, url, now)` | JSON 数组返回匹配的 Cookie 数组。以 `Set-Cookie:` 开头的单条响应头返回解析出的 Cookie 对象，包括删除指令 |

在 Windows 点加载环境脚本后，执行 `cargo build --release --locked` 生成宿主机 `target/release/pocket_core.dll`。Android 工程的 JVM 测试可通过 `-Dpocketchat.rust.lib` 指定此库。订阅解析结果仅用于预览，节点是否可用仍需交给 Mihomo 验证。

```powershell
javac -d target/jni-smoke tests/PocketRustCore.java
java -cp target/jni-smoke local.pocketchat.PocketRustCore (Resolve-Path target/release/pocket_core.dll).Path
```

## Kotlin UniFFI 接入（可选）

1. 将 `bindings/kotlin/com` 复制到 `app/src/main/java/com`，把 `dist/android/` 下的两个 ABI 目录复制到 `app/src/main/jniLibs/`。源码、绑定与库应来自同一次构建。
2. 使用 `minSdk = 26` 或以上。Manifest 声明 `android.permission.INTERNET`。添加 `implementation("net.java.dev.jna:jna:5.17.0@aar")` 和项目适配的 AndroidX WebKit。发布版保留 JNA 和绑定的反射名称，例如 `-keep class com.pocketchat.core.** { *; }` 和 `-keep class com.sun.jna.** { *; }`。
3. 在 WebView 首次加载前设置 UA 并检查[文档起始脚本支持](https://developer.android.com/reference/androidx/webkit/WebViewCompat)。示例为每个环境持久化独立种子，示例常数仅用于复现。
4. `WebViewClient.shouldInterceptRequest` 把请求 URL、当前顶层主机和白名单交给 `shouldBlockRequest`。命中后返回空的 `WebResourceResponse`。更新白名单时同步替换客户端快照。Service Worker 请求需要宿主接入相应回调。
5. 用最终 APK 在 16KB 设备或模拟器验证全部原生依赖，包括 JNA 的 `libjnidispatch.so`，同时检查 ZIP 对齐。参见 [Android 页大小指南](https://developer.android.com/guide/practices/page-sizes) 和 [JNA 变更记录](https://github.com/java-native-access/jna/blob/master/CHANGES.md)。

```kotlin
import com.pocketchat.core.*
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature

val profile = generateRandomProfile(OsPreset.ANDROID, 42uL)
val script = compileInjectionScript(profile)
webView.settings.javaScriptEnabled = true
webView.settings.userAgentString = profile.userAgent
check(WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT))
WebViewCompat.addDocumentStartJavaScript(webView, script, setOf("*"))
```

UniFFI 自动载入 `pocket_core`，无需另写 JNI 方法。异常类型包括 `SubscriptionException`、`FingerprintException`、`VaultException`，消息可直接用于中文提示。

## iPadOS 26 接入

在 macOS 上选择完整的 Xcode 26 与命令行工具，安装 Rust。脚本生成真机 arm64 及模拟器 arm64、x86_64 静态库。仅模拟器切片由 lipo 合并。Xcode 创建 `dist/ios/PocketCore.xcframework` 后，脚本以打包的头文件对 Swift 执行类型检查。参见 [Apple XCFramework 指南](https://developer.apple.com/documentation/xcode/creating-a-multiplatform-binary-framework-bundle)。

```bash
bash scripts/build-ios-xcframework.sh
# 也可启用 macOS 宿主库和真实 WebKit 规则编译测试
POCKET_TEST_WEBKIT=1 bash scripts/build-ios-xcframework.sh
```

1. 在应用 target 链接静态 `PocketCore.xcframework`，选择 **Do Not Embed**，把 `bindings/swift/PocketCore.swift` 加入该 target。框架内已包含 `PocketCoreFFI` 模块和头文件。
2. 每个环境分配独立的 `WKWebsiteDataStore`。对原生节点按协议构造 Network 框架的 SOCKSv5 或 HTTP CONNECT 配置，写入 [proxyConfigurations](https://developer.apple.com/documentation/webkit/wkwebsitedatastore/proxyconfigurations-cdc1)。需要认证时由宿主安全提供凭据。其余协议需宿主先启动 Mihomo 网关并绑定本地入口。核心只负责解析和分类。
3. 在发起导航前安装脚本和内容规则。切换环境时重建对应配置。更新白名单后重新编译并替换旧的规则列表。

```swift
import WebKit

@MainActor
func makeBrowser(store: WKWebsiteDataStore, seed: UInt64, hosts: [String]) async throws -> WKWebView {
    let profile = generateRandomProfile(osPreset: .ipadOs, seed: seed)
    let config = WKWebViewConfiguration()
    config.websiteDataStore = store
    let controller = config.userContentController
    controller.addUserScript(WKUserScript(
        source: try compileInjectionScript(profile: profile),
        injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    let json = compileWebkitContentRules(whitelistHosts: hosts)
    let rules: WKContentRuleListStore = .default()
    guard let list = try await rules.compileContentRuleList(
        forIdentifier: "pocket-\(seed)", encodedContentRuleList: json
    ) else { throw CocoaError(.coderInvalidValue) }
    controller.add(list)
    let view = WKWebView(frame: .zero, configuration: config)
    view.customUserAgent = profile.userAgent
    return view
}
```

## 数据契约

### 记忆库与凭据

`memory_upsert_item` 和 `memory_delete_item` 在同一事务中维护记录和 FTS5 索引。请使用应用私有目录，普通 SQLite 文件及 WAL 未加密，不要写入口令。测试路径 `:memory:` 在当前进程共享，使用 SQLite 内存日志。每条记录的 `id` 在库内唯一，`env_id` 标识环境，`kind` 支持 `bookmark/history/tab/note/env`。标题、URL、正文、标签均为字符串，`updated_at` 使用 Unix 秒，`pinned` 为布尔值。

`memory_search` 按环境和类型过滤，省略过滤条件会跨环境或跨类型查询。多词使用 AND，连续中日韩文本按重叠双字词组匹配，单字也可搜索。查询最多 4096 字节、64 个词组。结果按 BM25、置顶和新近程度排序，空查询按置顶、时间、ID 排序。`memory_stats` 的 `by_kind` 包含零计数，`db_bytes` 为整库逻辑页大小，不含 WAL 和共享内存文件。自动填充前调用 `vault_origin_matches`，仅在 HTTP(S) 协议、规范化主机及有效端口均匹配时允许填充。

### 路由与诊断

`classify_node_region` 优先识别节点名称，再检查主机。`rank_proxy_candidates` 接收 JSON 数组，每项至少提供 `id`、`name`、`host` 之一。可附加 `region`、`protocol`、`verified`、`reachable`、`ewma_ms`、`rtt_ms`、`failure_streak`、`congested`、`cooldown_ms`。冷却时间为同一时刻采样的剩余毫秒数。分数相同时保留原顺序，结果含原下标和原因码。

`evaluate_dns_leak_risk` 根据调用方提供的解析器、代理、DoH 状态与观测地区给出风险提示，不主动发起探测。输出诊断文本前用 `sanitize_diagnostic_text` 屏蔽凭据、订阅路径、Cookie 和非回环 IP。不要直接记录原始节点或请求。

### 传输与 Cookie

`plan_download_ranges` 接收已完成的闭区间数组，元素为 `[start,end]` 或同名字段对象，最多返回一百万个分块。JNI 返回数对数组。ZIP 清单为对象数组，字段为 `name`、`crc32`（无符号整数）、`compressed_size`、`uncompressed_size`、`compression_method`。标准单卷 ZIP/APK 按压缩数据字节统计，五项相同且压缩后至少 256 KiB 的未加密文件才可复用。不支持 ZIP64 或分卷。元数据仅用于估算，下载后应通过 `sha256_file_hex` 与可信目标摘要比对。

`parse_set_cookie_header` 接收单条响应头和请求 URL。Cookie 沿用下方 Netscape JSON 字段，另支持 `same_site`。过期时间为 Unix 秒，0 表示会话，-1 表示删除。`filter_cookies_for_url` 按域、路径、HTTPS、有效期筛选并按路径长度降序排列。浏览器仍需根据导航上下文执行 SameSite 和脚本访问限制。无分区键时拒绝 Partitioned。`merge_cookie_sets` 按名称、域、路径去重，后项优先，按系统时间清除过期项并从末尾保留指定数量。

### 订阅与节点

`normalize_subscription_url` 保留路径和查询的大小写，拒绝 userinfo、嵌入式空白、无效端口和非 HTTP(S) 协议。`extract_single_subscription_url` 对 JSON 或多个不同链接返回空值。`default_subscription_name` 取文件名主干或主机名。避免把原始剪贴板、URL、节点或异常上下文写入日志。

`fetch_subscription(url, timeout_ms, max_bytes)` 返回原始或解压后的字节。限额取调用值和 16 MiB 的较小者，压缩体与解压体分别检查。Tokio 使用跨跳转的单一截止时间，同步接收端另行限制等待时间。请求使用 `mihomo`，禁止自动代理、自动 Referer 和 HTTPS 降级，最多跟随五次跳转。只抓取用户信任的地址，HTTP 明文传输不提供机密性。

`parse_clash_yaml` 解析 `proxies` 数组。返回名称、类型、主机、端口、地区提示、配置 SHA-256 和两个路由标志。哈希覆盖合并后按键排序的完整节点，字段顺序不影响结果。令牌、账号等原配置字段不会作为节点属性导出。地区为启发式结果，空值表示未识别。

### 指纹与探针

`generate_random_profile` 使用 SplitMix64 为 iPadOS、macOS、Windows 11、Android 选择相关联的屏幕、硬件和语言参数。可修改 `FingerprintProfile` 全部字段，再调用 `compile_injection_script`。每帧只安装一次。WebRTC 默认禁用，可选仅中继或保持默认。噪声覆盖 Canvas 读回及导出、连续 RGBA8 WebGL 读回、音频样本和矩形快照。禁用 WebRTC 会影响通话，音频保护会修改通道样本。

`evaluate_self_check` 接收 JSON 对象，支持 snake_case、常见驼峰名称和嵌套探针，例如 `{"navigator":{"platform":"MacIntel"},"screen":{"width":820}}`。17 项可观测值分别给出 `pass`、`warn`、`fail`，对应一致、缺测、不一致。无需把种子交给网页。注入范围限页面世界，宿主还需处理网络请求头、Worker、系统时钟和实际布局。脚本无法保证匿名或屏蔽所有浏览器侧信道。

### Vault、TOTP 和 Cookie

`seal_environment_bundle` 接收最多 16 MiB 的 UTF-8 JSON 对象和非空口令。`open_environment_bundle` 认证成功后返回原文。项目定义的 v2 文本为 `PCENV.v2.<salt>.<nonce>.<ciphertext+tag>`，后三段使用无填充 Base64URL。每包随机盐 16 字节、Nonce 12 字节，AAD 为 ASCII `PCENV.v2`。Argon2id v19 使用 19456 KiB、2 次迭代、1 路，导出 32 字节 AES-256-GCM 密钥，附加 16 字节标签。口令按原始 UTF-8 参与派生。错误口令和篡改统一拒绝。应用负责系统密钥存储和明文生命周期。参数依据 [OWASP Argon2id 建议](https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html#argon2id)。

`generate_totp` 接收 Base32 和 Unix 秒数，使用 SHA-1、6 位、30 秒。新周期剩余 30 秒。测试取 [RFC 6238 附录 B](https://www.rfc-editor.org/rfc/rfc6238.html#appendix-B) 全部六组 SHA-1 向量的末六位。

`cookies_json_to_netscape` 与 `cookies_netscape_to_json` 互转 JSON 数组和七列 TSV，支持 `#HttpOnly_`。`expires` 为 Unix 秒，0 表示会话。域名以点开头时必须允许子域。未知字段会报错，避免静默丢失 TSV 无法表达的属性。示例只含合成数据。

```json
[{"domain":"sub.example.com","include_subdomains":false,"path":"/","secure":true,"expires":0,"name":"theme","value":"demo","http_only":true}]
```

### 广告策略

`should_block_request` 复用两个只读 Aho-Corasick 自动机。`compile_webkit_content_rules` 从相同的 DNS 标签和路径片段生成 [Safari Content Blocker JSON](https://developer.apple.com/documentation/safariservices/creating-a-content-blocker)。匹配 HTTP(S) 主机和路径，忽略查询串与片段。两端白名单都传裸主机，不带协议、端口或星号。按小写 ASCII 或 Punycode 匹配顶层页面和其子域。规则一致性测试遍历全部内置模式的正反例。实际拦截范围还取决于 WebView 向宿主开放的请求类型。
