import SwiftUI

extension View {
    @ViewBuilder func liquid<S: Shape>(_ shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            materialChrome(shape)
        }
        #else
        materialChrome(shape)
        #endif
    }

    private func materialChrome<S: Shape>(_ shape: S) -> some View {
        background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(LinearGradient(colors: [.white.opacity(0.66), .gray.opacity(0.23)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 0.6)
                .allowsHitTesting(false))
            .shadow(color: .black.opacity(0.065), radius: 7, y: 3)
    }
}

struct ChromeCluster<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 6) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

struct GlassButton: View {
    let symbol: String
    let name: String
    let action: () -> Void
    init(_ symbol: String, _ name: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.name = name
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                .frame(width: 42, height: 42).contentShape(Circle())
        }
        .buttonStyle(.plain).liquid(Circle()).accessibilityLabel(name).help(name)
    }
}

struct GlassSearch: View {
    @Binding var text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索环境或地区", text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("清空搜索")
            }
        }
        .font(.subheadline).padding(.horizontal, 13).frame(minHeight: 42).liquid(Capsule())
    }
}
