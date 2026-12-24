import SwiftUI

@main
struct PocketChatApp: App {
    var body: some Scene {
        WindowGroup { WindowRoot() }
    }
}

private struct WindowRoot: View {
    @State private var workspace = Workspace()
    @AppStorage("appearance") private var appearance = Appearance.system
    @Environment(\.colorScheme) private var system
    @Environment(\.scenePhase) private var phase

    var body: some View {
            let palette = appearance.resolve(system)
            Group {
                if let issue = workspace.loadFailure {
                    ContentUnavailableView("无法打开环境库", systemImage: "lock.trianglebadge.exclamationmark",
                                           description: Text(issue + "。原文件已保留，请解锁设备后重启。"))
                } else {
                    Workbench()
                        .task(priority: .background) { await workspace.updates.check(automatically: true) }
                }
            }
            .environment(workspace)
            .environment(\.palette, palette)
            .tint(palette.accent)
            .foregroundStyle(palette.ink)
            .background(palette.canvas.ignoresSafeArea())
            .preferredColorScheme(appearance.scheme)
            .privacySensitive()
            .overlay {
                if phase != .active {
                    ZStack {
                        palette.canvas.ignoresSafeArea()
                        Image(systemName: "lock.shield.fill").font(.largeTitle).foregroundStyle(palette.accent)
                    }
                }
            }
    }
}
