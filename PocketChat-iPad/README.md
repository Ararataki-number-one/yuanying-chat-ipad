# PocketChat · 独立环境浏览器 1.1.0（构建 3）

面向 iPad 和 iPhone 的原生 SwiftUI 应用。最低系统为 iOS / iPadOS 17.0。工程包含共享 Scheme、应用图标、隐私清单、XCTest 宿主测试和独立 Swift Package。无需安装第三方运行依赖或运行 XcodeGen。

**验证状态**　工程在 Windows 创建。OpenStep、Swift 语法树、资源、引用、JavaScript 和测试向量已检查。Apple 平台编译、签名、模拟器与真机行为需要在 Mac 验收。下方脚本会将 Swift 编译警告按错误处理。

## 两种构建方式

### Swift Fallback · 开箱运行

在 Mac 安装 Xcode 26 和 iOS 模拟器后，在仓库根目录执行下列命令，选择 iPad 模拟器，按 ⌘R。

```sh
open PocketChatIPad.xcodeproj
```

不需要 Rust、相邻仓库、XcodeGen、Node 或远程 Swift 包。Swift 引擎保留原有 PocketBrowserCore。为了在无 Rust 时也能交换加密环境包，本地 SwiftPM 包还编译随仓库提供的 [Argon2 参考 C 源码](RustCore/CArgon2/ORIGIN.md)，AES-GCM 使用系统 CryptoKit。无需单独安装 C 库。

### Rust Core (UniFFI) · 双端同核

使用完整 Xcode 26、rustup 和 Cargo。仓库已包含 `pocket-core 0.2.0`（`2fa759d`）及其锁文件和生成绑定。以下命令在 `PocketChat-iPad/` 目录运行。切换前先关闭工程。

```sh
# 二选一
bash scripts/build-rust-xcframework.sh
POCKET_CORE_DIR="/path/to/pocket-core" bash scripts/build-rust-xcframework.sh

open PocketChatIPad.xcodeproj
bash scripts/verify-mac.sh
```

脚本调用内核的 `scripts/build-ios-xcframework.sh`，沿用应用最低版本 17.0。它检查真机 arm64、模拟器 arm64 和 x86_64 切片与头文件，再同步 `RustCore/PocketCore.xcframework`、`PocketCore.swift`、`PocketCoreFFI.h` 和 `PocketCoreFFI.modulemap`。首次构建可能需要联网安装 Rust target 及 Cargo 依赖。可设置 `POCKET_TEST_WEBKIT=1` 让上游脚本另测 macOS WebKit。

Xcode 链接本地包 `RustCore` 的 `PocketCoreSupport` 产品。SwiftPM 将二进制作为静态库链接，绑定独立编译为 `PocketCore` 模块。Xcode 26.6 由包管理切片头文件，请保留 `SWIFT_INCLUDE_PATHS` 中的原有配置，避免重复添加 XCFramework 的 Headers。`RustCoreBridge` 使用 `#if canImport(PocketCoreFFI)` 分发。在「外观与设置 → 引擎状态」核对版本及模块数。

- 已有配套二进制时，将框架和同版本绑定放到 `RustCore/` 后执行 `bash scripts/build-rust-xcframework.sh --use-existing`。
- 回到无 Rust 模式用 `bash scripts/build-rust-xcframework.sh --swift-only`。旧产物移入本项目的 `.build/`。切换后重新打开工程。生成的 XCFramework 和用于刷新 SwiftPM 清单缓存的 `Package@swift-6.swift` 不纳入版本控制。
- 两种构建均使用原有应用标识和本地环境文件。已有指纹参数不会自动重置。种子可完整读写 UInt64，原有 UInt32 配置仍可读取。

| 功能 | Swift Fallback | Rust Core (UniFFI) |
| --- | --- | --- |
| 订阅 | Swift 清洗、命名、URLSession 下载、YAML 子集 | Rust 提取、规范化、命名、抓取与 Clash 解析。按行核对原生认证和 TLS 选项 |
| 指纹 | Swift 预设与脚本，19 项自检 | 确定性预设、Rust 编译注入脚本、17 项评估。缺测标为问号 |
| WebKit | 19 个第三方跟踪域名，精确顶层例外 | 62 条主机及路径规则，例外包含顶层主机及子域。请求匹配器供一致性测试 |
| TOTP | CryptoKit，SHA-1/256/512、6 或 8 位 | SHA-1、6 位、30 秒调用 Rust。其余配置继续使用 CryptoKit |
| 留白记忆 | JSON 恢复内存索引，匹配英文单词与连续中日韩文字 | SQLite FTS5、CJK 双字切分及 BM25 相关性排序 |
| 网络 | 本地地区、评分、DNS 风险与诊断脱敏 | 调用 routing 模块，节点地区标签与实测出口分开显示 |
| Cookie | Swift 解析与匹配，使用锁定版本的公共后缀列表 | Rust 校验 Set-Cookie、域名、路径、有效期和合并规则。WebKit 管理网页会话 |
| PCENV.v2 | Argon2 参考库 + CryptoKit | Rust 封装和认证解密 |

## 与 Android 交换 .pcenv v2

进入「外观与设置 → 环境导入导出」。导出时输入并确认长口令，选择保存位置。导入时输入原口令，选取 `.pcenv` 文件，解密后预览，确认后新建独立环境。应用为新环境分配新 UUID，初始线路使用系统网络。即使名称相同也会保留旧环境。请在首次浏览前核对代理和白名单。

- **载荷约定**　共享内核接收任意 UTF-8 JSON 对象。应用使用 [完整样例](scripts/fixtures/environment-v2.json) 中的 `pocketchat.environment.v2`。必填字段为 `schema`、`name`（1–60 字符）、`region`（最多 40 字符）、`fingerprint` 和 `exceptions`（至多 1024 个互异的规范化小写主机）。指纹的 `presetAgent` 可省略，`seed` 请用无符号 64 位整数读写。文件不包含本机 UUID、代理或订阅凭据、密码本、TOTP、Cookie、网站存储或下载。仅在内存中处理明文和口令，文件选择器只接收加密导出内容。
- **Android 接入**　采用同一份 Kotlin 绑定，按上述样例序列化配置，调用 `sealEnvironmentBundle(json, passphrase)`，把返回字符串按 UTF-8 原样写入文件。读取时调用 `openEnvironmentBundle(text, passphrase)` 并校验字段。在后台线程执行。共享加密封装本身不规定应用字段，其他载荷或旧版本包需要先转换。XCTest 内置 Kotlin/JNA 在桌面 JVM 生成的密文样例。
- **加密封装**　`PCENV.v2.<salt>.<nonce>.<ciphertext+tag>`，各段为无填充 Base64URL。口令按原始 UTF-8 处理，保留空格。Argon2id v19 使用 19456 KiB、2 次迭代、1 路、16 字节随机盐，派生 32 字节密钥。AES-256-GCM 使用 12 字节随机 nonce 和 16 字节标签，AAD 为 `PCENV.v2`。JSON 最大 16 MiB。错误口令、篡改、错误版本或无效字段都不会写入工作区。

## 用 Mac 打开与签名

1. 将仓库完整复制到 Mac 的本地可写目录。选择完整 Xcode 26，确认安装了 iOS 平台与所需模拟器运行时。打开 `PocketChatIPad.xcodeproj`，选择 **PocketChatIPad** 方案。单独打开 `Package.swift` 只会加载可移植核心和测试。
2. 在设备列表选择 iPad 或 iPhone 模拟器，按 ⌘R。首次启动会创建一个名为「个人空间」的本地环境，默认跟随系统网络。没有预置账号、订阅或外部主页。
3. 真机运行时，在 Xcode → Settings → Accounts 中登录 Apple 账户并接受协议。进入项目 → TARGETS → PocketChatIPad → Signing & Capabilities，保留 Automatically manage signing，选择自己的 Personal Team，把 `app.pocketchat.PocketChatIPad` 换成个人唯一的反向域名。若在真机上运行测试，也为测试 Target 选择相同团队和独立标识。
4. 连接并信任设备，按提示启用开发者模式，选择设备后按 ⌘R。免费个人签名用于个人设备测试，描述文件通常 7 天后到期，届时用原 Bundle ID 重新运行。更换签名身份或应用标识可能导致原有沙箱和钥匙串不可访问。[Apple 个人团队说明](https://developer.apple.com/help/account/basics/about-your-developer-account)

### 一键构建与测试

在工程根目录运行以下命令。默认流程会检查 plist、PBX 与方案，运行 SwiftPM 单测，并构建通用模拟器 Debug 应用和测试包、通用真机 Release 应用。两次构建均关闭签名。

```sh
bash scripts/verify-mac.sh
```

若还要实际执行宿主 XCTest，先用 `xcrun simctl list devices available` 找到 iOS 模拟器的 UDID，再将该 UDID 作为脚本第一个参数。也可以在 Xcode 选择模拟器后按 ⌘U。有 XCFramework 时，脚本先验证 Rust 模式，再在独立临时目录复验无 Rust 模式。应用构建脚本还加入当前 Mac 架构的调试切片，使 `swift test` 能实际调用 Rust。仅提供 iOS 切片的外部预编译包在 macOS 上仍使用 Swift Fallback。CI 在构建框架前后分别以警告即错误的方式测试两个引擎。

### 重建与静态审计

- 仅需核心测试时运行 `swift test`。包使用 Swift tools 5.10，Foundation 逻辑可在其他 Swift 平台测试。HMAC 代码及对应向量测试需要 CryptoKit，WebKit 集成测试只在 Xcode 宿主目标运行。
- 随仓库交付的工程由 `node scripts/make-project.mjs` 按路径生成稳定 ID，同时重建共享方案。另一种重建方式是安装 XcodeGen 2.40+ 后运行 `xcodegen generate --spec project.yml`。两种方式都会重写工程文件，请先保存个人签名修改。
- 原始交付工程可运行 `node scripts/audit.mjs`，使用支持 `crypto.argon2Sync` 的 Node 24.7+。Windows 通过 PowerShell 验证 XML，其他系统使用 Python 3。脚本检查固定目录、显式 PBX 引用、未绑定团队的签名基线、Swift 词法和大写符号、PNG、JS 探针、填充脚本与 RFC 样例。自定义团队、Xcode 自动改写或 XcodeGen 重建后，结构可能不同，按自身配置调整审计。词法检查不具备 SDK 类型推断能力。
- 主机已执行 `cargo build -p pocket-core` 时，可用 `python scripts/check-uniffi.py` 核对 31 个 Swift 校验值与 C 导出、执行全部 31 个 ABI 调用。默认使用相邻内核的 `target/debug`，也可传入受信任的宿主动态库路径。订阅测试只访问本机回环。单测 `node scripts/pcenv-test.mjs` 用独立实现验证 Kotlin 样包。
- 可选的第二套语法检查见 `scripts/crosscheck.py` 文件头。安装其列出的 Python 依赖后执行 `python scripts/crosscheck.py`。对有条件编译的文件分别解析两个引擎分支。Tree-sitter 对 UniFFI 文档属性的兼容处理只发生在内存中，原始绑定另由 Mac 端 `swiftc -parse` 检查。

## 工作台

在总览搜索框输入关键词，或在任意面板点顶栏放大镜（⌘K）。选「全部 / 环境 / 书签 / 历史 / 笔记」可缩小范围。结果会标明所属环境，点击链接将使用原环境打开。网页加载完成后，在地址栏菜单点「添加书签」。点搜索框上方的书写图标新建笔记，使用结果右侧菜单编辑或删除。

| 入口 | 用法 |
| --- | --- |
| 总览与环境列表 | 查看打开标签的环境、独立代理配置、已测通线路和选中环境的防护开启率。点击环境卡直接打开，左上角弹出导航，右上角切换检查器。 |
| 浏览器 | 输入 HTTP(S) 地址或搜索词，缺省使用 HTTPS。搜索词交给 DuckDuckGo。点标签数查看缩略图、全选或批量关闭。窄屏前后退、桌面布局、缩放、白名单收进地址栏菜单。桌面布局保持环境指定的 UA。 |
| 网络与订阅库 | 选择系统、手动代理或订阅节点。在检查器或网络页主动测速。线路修改关闭该环境的标签，登录数据保留。 |
| 指纹实验室 | 选系统预设，调整参数和固定种子。保存会关闭旧标签。自检读取当前页，空环境会先创建本地空白标签。 |
| 凭据与下载 | 经设备认证使用密码本、导入导出登录 Cookie。下载需要逐项确认。文件可分享和删除。 |
| 外观与设置 | 查看引擎，导入导出加密环境包，热切换主题，重命名环境、调整地区标签、移除白名单、关闭标签、重置网站数据或永久删除环境。至少保留一个环境。 |

### SymHost 设计取值

| 主题 | 画布 / 卡片 | 主字 / 辅字 | 强调 |
| --- | --- | --- | --- |
| 原装极简浅色 | #F5F5F7 / #FFFFFF | #1D1D1F / #6E6E73 | #0071E3 |
| 曜石深色 | #0B0F17 / #141C2B | #E6EEF8 / #94A3B8 | #2997FF |
| 暖砂创作者 | #F6EFE2 / #FBF7EF | #2F2418 / #75624C | #9A5B13 |

沿用三份 CSS 中的表面层级与颜色。以 AITown 的状态色点、分组指标、表面留白和等宽数字组织信息。系统字体自动选择中文字体。卡片使用 22 pt 连续圆角和 0.55 pt 描边。参考 PlatformChrome 的胶囊与浮动触控布局，在 Swift 6.2 编译器及 iOS 26 双重条件满足时使用 [Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)。较早 SDK 或系统使用超薄材质、高光和阴影。控件层级相同，光学效果受系统影响。

常规宽度从 750 pt 起启用侧栏，980 pt 起同时显示检查器。较窄窗口、辅助功能大字号或紧凑宽度使用浮动导航与 Sheet。可单独收起 iPad 两侧栏。

## 数据边界与实现

- **留白记忆**　跨环境搜索只在本机运行。环境仅索引名称、地区、系统类别、标识和最近使用时间。成功加载的普通网页按环境和链接去重，每个环境最多保存 200 条历史。链接去掉查询参数和片段，跳过含用户信息、常见敏感路径或长令牌的链接，可能无法恢复网页原状态。设置中可暂停历史记录或单独清除当前环境的历史。重置网站数据会清除该环境的历史，删除环境还会移除书签和笔记。
- **存储**　Application Support 下的 `pocket_library.json` 保存书签、历史和笔记，Rust 使用同目录的 `pocket_memory.sqlite3` 建立索引。两个文件启用 iOS 完整文件保护并排除备份。Swift 模式移除旧 SQLite 缓存，启动时从本机数据恢复内存索引。记忆不随环境包或网络诊断导出。笔记和网页标题可能含个人信息，设备解锁后可在应用内跨环境检索，请勿在笔记中存放密码。

- **网站数据**　每个 UUID 对应一个 [WKWebsiteDataStore](https://developer.apple.com/documentation/webkit/wkwebsitedatastore)。同一环境中的标签共享 Cookie、LocalStorage、IndexedDB 和 WebKit 允许的网站缓存与 Service Worker。存储保留受系统配额、隐私策略和源权限影响。标签、缩略图、测速读数和探针结果仅保存在内存，应用退出后不会恢复打开的标签。重置登录会清理该环境的网站数据，密码本、下载、订阅和偏好保留。删除环境会额外清理这些本地数据。导出到其他 App 的副本需单独管理。
- **代理**　系统模式沿用网络或 VPN。独立模式使用 [ProxyConfiguration](https://developer.apple.com/documentation/network/proxyconfiguration) 与环境数据仓库绑定，HTTP 使用 CONNECT，HTTPS 对代理端再启用 TLS，SOCKS5 由系统实现。显式关闭代理失败后的自动回退。明文 HTTP 与无加密的 SOCKS5 认证仅应在可信网络使用。凭据存入本机钥匙串。订阅节点库以每环境独立 AES-GCM 密钥加密，密钥存放在钥匙串。
- **订阅**　粘贴一条 HTTP 或 HTTPS URL，支持 IP 和端口。支持零宽字符及附带文案清理、重定向降级拒绝、流式 16 MiB 上限、常规 YAML 块列表和单行流式映射。导入 `proxies`，不执行配置。Swift 读取器不展开锚点、provider 或多行流式结构。Rust 解析结果不携带认证字段，应用仅对名称、类型、主机与端口逐项一致的行补全原生连接选项。无法核实的节点需通过网关使用。每个环境保存最近一次成功导入的节点库，原始 URL 不落盘。Swift 订阅下载使用系统网络。Rust 下载不走环境或系统 HTTP 代理，取消后会丢弃结果，已发送的请求可能持续至超时。为支持任意 HTTP 网页和订阅，Info.plist 启用了全局 [NSAllowsArbitraryLoads](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowsarbitraryloads)。这会放宽整个应用的 ATS 策略，明文链路可能暴露令牌，优先使用 HTTPS。仅部署于受控域名时应移除此例外并按需限定域名，发布前复核审核说明。
- **非原生节点**　VLESS、Hysteria2、加密 SOCKS5 或需定制 SNI 等配置由用户的 Mihomo 实例转发。先在网关选择上游，开启可达的 SOCKS5、HTTP 或 mixed 端口，再用本机快捷入口或粘贴可信局域网地址并应用。127.0.0.1 代表当前 iPhone / iPad，电脑上的服务需填写电脑局域网地址并允许本地网络访问。网关应限制来源并启用认证。本项目不包含 VPN 或 PacketTunnel 扩展，没有申请相关 entitlement。
- **检测**　用户触发测速后，应用使用相同代理配置的临时 URLSession 访问 [Cloudflare trace](https://www.cloudflare.com/cdn-cgi/trace)。服务会看到出口地址，客户端校验后丢弃 IP。分享内容限于脱敏的线路类型、地区、延迟和 DNS 风险提示。出口检测没有提供解析服务器和 DoH 状态，因此显示保护尚未确认。
- **指纹防护**　每个环境独立种子，页面开始时向所有 frame 注入脚本，主框架自检分别显示 Rust 17 项或 Swift 19 项结果。媒体与字体开关由 iPad 侧补充。总览是八组开关的配置比例。网页仍能更改或检测运行环境。覆盖范围不含 Worker、TLS、完整字体和所有系统时间接口，改 UA 不会改变底层 WebKit。Canvas、WebGL、音频和布局扰动可能影响编辑或导出精度。WebRTC 默认禁止，仅中继模式强制 ICE relay，依赖网站配置 TURN。TURN 仍可能看到实际地址，系统没有在此接口提供强制 WebRTC 走 HTTP/SOCKS 的保证。
- **拦截**　首次导航前使用 WKContentRuleListStore 编译当前引擎生成的 JSON。两种模式的白名单范围见上表。变更后重载相应环境的标签。规则列表范围有限。
- **凭据**　登录记录按 UUID 隔离在设备钥匙串，使用设备密码或生物识别解锁。填充校验当前 HTTPS 主框架的协议、主机、端口与表单动作，使用隔离脚本世界，要求唯一可见密码表单，用户自行提交。目标网站能读取填入值。TOTP 接受 Base32，支持 SHA-1 / SHA-256 / SHA-512 及 6 / 8 位动态口令。[RFC 6238](https://www.rfc-editor.org/rfc/rfc6238.html)
- **Cookie**　JSON 数组或 Netscape 七列，UTF-8，导入上限 2 MiB 与 2,000 条。写入前展示域名、校验属性并过滤过期记录，写入后回读核对。WebKit 不提供跨 Cookie 原子事务，中断或拒收时可能部分成功。分区 Cookie 不支持安全往返，Netscape 无 SameSite。导出文件为明文，请仅对自有账号操作并妥善保管。
- **下载**　通过 WKDownload 沿用 WebKit 上下文，独立目录和记录索引。每个环境最多同时 4 项。未确认的请求 60 秒后取消。支持前台进度、取消、分享与删除，关闭应用中断的下载会记录状态，未实现后台续传。

## 验收建议

在 iPhone、iPad 横竖屏、窄分屏和不同动态字号下轮换三种主题，检查工具栏与键盘。对同一自有测试站点创建 A、B 两个环境，写入不同 Cookie 与本地存储，重启后分别检查，再只重置 A。对每种代理先使用正常节点再断开节点，核对服务器访问日志和失败行为。用测试账号验证表单跨来源拒填、Cookie 文件回读、验证码和下载隔离。最后对照运行中页面的指纹自检结果，检查关闭或重开标签后的种子稳定性。
