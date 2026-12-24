import SwiftUI

enum Appearance: String, CaseIterable, Identifiable {
    case system, defaultLight, obsidianDark, warmStudio
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "跟随系统"
        case .defaultLight: "原装极简浅色"
        case .obsidianDark: "曜石深色"
        case .warmStudio: "暖砂创作者"
        }
    }
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .obsidianDark: .dark
        default: .light
        }
    }
    func resolve(_ system: ColorScheme) -> Palette {
        switch self {
        case .system: system == .dark ? .dark : .light
        case .defaultLight: .light
        case .obsidianDark: .dark
        case .warmStudio: .warm
        }
    }
}

private extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct Palette: Sendable {
    let canvas, sidebar, card, raised, ink, sub, line, accent, good, bad: Color
    static let light = Palette(
        canvas: Color(rgb: 0xf5f5f7), sidebar: Color(rgb: 0xfafafc), card: .white, raised: Color(rgb: 0xf5f5f7),
        ink: Color(rgb: 0x1d1d1f), sub: Color(rgb: 0x6e6e73), line: .black.opacity(0.08),
        accent: Color(rgb: 0x0071e3), good: Color(rgb: 0x188444), bad: Color(rgb: 0xd70015))
    static let dark = Palette(
        canvas: Color(rgb: 0x0b0f17), sidebar: Color(rgb: 0x0d121c), card: Color(rgb: 0x141c2b), raised: Color(rgb: 0x1a2436),
        ink: Color(rgb: 0xe6eef8), sub: Color(rgb: 0x94a3b8), line: Color(rgb: 0x94a3b8).opacity(0.16),
        accent: Color(rgb: 0x2997ff), good: Color(rgb: 0x30d158), bad: Color(rgb: 0xff453a))
    static let warm = Palette(
        canvas: Color(rgb: 0xf6efe2), sidebar: Color(rgb: 0xece2d0), card: Color(rgb: 0xfbf7ef), raised: Color(rgb: 0xefe6d5),
        ink: Color(rgb: 0x2f2418), sub: Color(rgb: 0x75624c), line: Color(rgb: 0x785c36).opacity(0.16),
        accent: Color(rgb: 0x9a5b13), good: Color(rgb: 0x3c7d44), bad: Color(rgb: 0xc92a2a))
}

private enum PaletteKey: EnvironmentKey { static let defaultValue = Palette.light }
extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

struct Bento<Content: View>: View {
    @Environment(\.palette) private var p
    @ViewBuilder var content: () -> Content
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 12, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(p.card, in: shape)
            .overlay(shape.strokeBorder(p.line, lineWidth: 0.55).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.022), radius: 2, y: 1)
    }
}

struct StatusPill: View {
    let label: String
    let tone: Color
    init(_ label: String, _ tone: Color) { self.label = label; self.tone = tone }
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(tone).frame(width: 6, height: 6)
            Text(label).font(.caption.weight(.semibold)).monospacedDigit()
        }
        .foregroundStyle(tone)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(tone.opacity(0.1), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct MetricTile: View {
    @Environment(\.palette) private var p
    let label, symbol, value, caption: String
    let fraction: Double
    var body: some View {
        Bento {
            Label(label, systemImage: symbol).font(.subheadline.weight(.medium)).foregroundStyle(p.sub)
            Text(value).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText())
            GeometryReader { proxy in
                Capsule().fill(p.raised).overlay(alignment: .leading) {
                    Capsule().fill(p.accent).frame(width: max(0, proxy.size.width * min(1, fraction)))
                }
            }.frame(height: 5)
            Text(caption).font(.caption).foregroundStyle(p.sub).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }
}
