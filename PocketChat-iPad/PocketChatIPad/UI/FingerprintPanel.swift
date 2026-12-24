import SwiftUI

private struct FingerprintDraft: Equatable {
    var profile: FingerprintProfile
    var width, height, scale, languages: String

    init(_ profile: FingerprintProfile) {
        self.profile = profile
        width = String(profile.width)
        height = String(profile.height)
        scale = String(profile.dpr)
        languages = profile.languages.joined(separator: ", ")
    }

    mutating func select(_ os: FingerprintProfile.OS) {
        profile.applyPreset(os)
        width = String(profile.width)
        height = String(profile.height)
        scale = String(profile.dpr)
    }

    func resolved() throws -> FingerprintProfile {
        var value = profile
        value.width = Int(width) ?? 0
        value.height = Int(height) ?? 0
        value.dpr = Double(scale.replacingOccurrences(of: ",", with: ".")) ?? 0
        let separator = CharacterSet(charactersIn: ",，").union(.whitespacesAndNewlines)
        value.languages = languages.components(separatedBy: separator).filter { !$0.isEmpty }
        try value.validate()
        return value
    }
}

struct FingerprintPanel: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.palette) private var p
    @State private var draft = FingerprintDraft(FingerprintProfile())
    @State private var confirm = false
    private var saved: FingerprintDraft { FingerprintDraft(workspace.current.fingerprint) }
    private var changed: Bool { saved != draft }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                diagnostics
                device
                locale
                graphics
                restrictions
                Button("保存指纹设置") { confirm = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!changed)
            }
            .padding(16)
            .frame(maxWidth: 840)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: workspace.current.id, initial: true) { _, _ in draft = saved }
        .onChange(of: workspace.current.fingerprint) { _, _ in draft = saved }
        .confirmationDialog("应用设置将关闭当前环境的全部标签页。未提交的表单内容会丢失。",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button("保存并关闭标签") {
                do {
                    let value = try draft.resolved()
                    try workspace.setFingerprint(value)
                    draft = FingerprintDraft(value)
                } catch { workspace.notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var diagnostics: some View {
        Bento {
            HStack {
                Label("页面自检", systemImage: "checkmark.shield").font(.headline)
                Spacer(minLength: 4)
                if changed { StatusPill("未保存", p.accent) }
            }
            Text("自检读取当前页面主框架的 \(FingerprintEngine.probeCount) 项参数。网页可改写结果，无法测量网络指纹或后台 Worker。")
                .font(.footnote).foregroundStyle(p.sub)
            if changed {
                Button("放弃修改") { draft = saved }.buttonStyle(.bordered)
            } else {
                Button {
                    workspace.inspect()
                } label: {
                    Label(workspace.inspecting ? "正在检测…" : "运行指纹实时自检", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(.borderedProminent).disabled(workspace.inspecting)
                if let failure = workspace.session.inspectionError {
                    Text(RustCoreBridge.sanitizeDiagnosticText(raw: failure)).font(.footnote).foregroundStyle(p.bad)
                }
                if !workspace.probes.isEmpty {
                    let passed = workspace.probes.filter(\.passed).count
                    DisclosureGroup("一致 \(passed) / \(workspace.probes.count) · 查看明细") {
                        ForEach(workspace.probes) { result in
                            Divider()
                            VStack(alignment: .leading, spacing: 4) {
                                let unavailable = result.status == "warn"
                                Label(result.name, systemImage: unavailable ? "questionmark.circle" :
                                    (result.passed ? "checkmark.circle" : "exclamationmark.triangle"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(unavailable ? p.sub : (result.passed ? p.good : p.bad))
                                Text(result.detail).font(.caption).foregroundStyle(p.sub)
                                    .monospacedDigit().textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.font(.subheadline.monospacedDigit())
                }
            }
        }
    }

    private var device: some View {
        Bento {
            Label("设备与浏览器", systemImage: "laptopcomputer.and.iphone").font(.headline)
            LabeledContent("系统预设") {
                Menu(draft.profile.os.rawValue) {
                    ForEach(FingerprintProfile.OS.allCases, id: \.self) { os in
                        Button(os.rawValue) { draft.select(os) }
                    }
                }
            }
            Text("切换预设会重设设备参数、显卡和 UA。浏览内核始终为 WebKit。")
                .font(.caption).foregroundStyle(p.sub)
            field("User-Agent", $draft.profile.customAgent, hint: "留空使用预设")
            if draft.profile.customAgent.isEmpty {
                Text(draft.profile.userAgent).font(.caption2.monospaced()).foregroundStyle(p.sub)
            }
            field("navigator.platform", $draft.profile.platform)
            Stepper("CPU · \(draft.profile.cpu) 核", value: $draft.profile.cpu, in: 1...128)
            Stepper("内存 · \(draft.profile.memory) GB", value: $draft.profile.memory, in: 1...128)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 8)], spacing: 8) {
                field("宽度", $draft.width).keyboardType(.numberPad)
                field("高度", $draft.height).keyboardType(.numberPad)
                field("DPR", $draft.scale).keyboardType(.decimalPad)
            }
        }.font(.subheadline.monospacedDigit())
    }

    private var locale: some View {
        Bento {
            Label("语言与时区", systemImage: "globe.asia.australia").font(.headline)
            HStack {
                Button("中文") { draft.languages = "zh-CN, zh, en" }
                Button("English") { draft.languages = "en-US, en" }
            }.buttonStyle(.bordered)
            field("语言顺序", $draft.languages, hint: "zh-CN, en-US")
            field("IANA 时区", $draft.profile.timeZone, hint: "Asia/Shanghai")
            Menu("常用时区") {
                ForEach(["UTC", "Asia/Shanghai", "Asia/Tokyo", "Asia/Singapore", "Europe/London",
                         "Europe/Berlin", "America/New_York", "America/Los_Angeles"], id: \.self) { zone in
                    Button(zone) { draft.profile.timeZone = zone }
                }
            }
        }.font(.subheadline)
    }

    private var graphics: some View {
        Bento {
            Label("渲染与音频", systemImage: "square.3.layers.3d").font(.headline)
            field("WebGL Vendor", $draft.profile.vendor)
            field("WebGL Renderer", $draft.profile.renderer)
            Divider()
            LabeledContent("种子", value: String(draft.profile.seed)).monospacedDigit()
            Button("随机刷新种子", systemImage: "shuffle") { draft.profile.renewSeed() }
            Text("刷新种子后保留当前设备参数。像素和采样值的变化可能影响图像导出或音频编辑。")
                .font(.caption).foregroundStyle(p.sub)
            Toggle("Canvas 噪声", isOn: $draft.profile.canvas)
            Toggle("WebGL 噪声", isOn: $draft.profile.webGL)
            Toggle("音频噪声", isOn: $draft.profile.audio)
            Toggle("ClientRects 微扰", isOn: $draft.profile.rects)
        }.font(.subheadline)
    }

    private var restrictions: some View {
        Bento {
            Label("隐私选项", systemImage: "hand.raised").font(.headline)
            Picker("WebRTC", selection: $draft.profile.rtc) {
                Text("禁止").tag(FingerprintProfile.RTC.disabled)
                Text("仅中继").tag(FingerprintProfile.RTC.relay)
            }.pickerStyle(.segmented)
            Text("仅中继要求网页提供 TURN 服务器。TURN 服务器可能看到真实地址，连接不保证经环境代理。")
                .font(.caption).foregroundStyle(p.sub)
            Toggle("禁止媒体采集与设备枚举", isOn: $draft.profile.media)
            Toggle("限制本机字体查询", isOn: $draft.profile.fonts)
            Toggle("Do Not Track", isOn: $draft.profile.dnt)
            Text("这些选项只影响网页脚本可访问的接口。DNT 通过 navigator 表达偏好。")
                .font(.caption).foregroundStyle(p.sub)
        }.font(.subheadline)
    }

    private func field(_ title: String, _ value: Binding<String>, hint: String = "") -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(p.sub)
            TextField(hint, text: value, axis: .vertical)
                .accessibilityLabel(title)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.subheadline).monospacedDigit()
                .padding(10)
                .background(p.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
