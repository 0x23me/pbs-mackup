import AppKit
import PBSMackupKit
import SwiftUI

// Screenshot modes for development; debug builds only.
#if DEBUG

/// `PBSMackup --render settings <file.png> [backup|server|key]` renders a window's content to a
/// PNG and exits, without the menu bar item, Keychain or launchd job.
/// PBS_MACKUP_RENDER_SOURCES sets the backed-up folders.
enum Render {
    static var active = false

    static func run(_ arguments: [String]) -> Never {
        active = true
        guard arguments.count >= 2 else { print("usage: PBSMackup --render settings|timeline|restore|login-items <file.png>"); exit(64) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let view: AnyView, size: NSSize
        switch arguments[0] {
        case "timeline": (view, size) = (AnyView(TimelineView()), NSSize(width: 940, height: 700))
        case "login-items":
            let preview = MainActor.assumeIsolated { LoginItemsView.preview(arguments.dropFirst(2).first) }
            (view, size) = (AnyView(LoginItemsView(request: preview.request, preview: preview.model)), NSSize(width: 520, height: 480))
        case "restore": (view, size) = (AnyView(RestoreView(preview: RestoreView.previewState(arguments.dropFirst(2).first))), NSSize(width: 600, height: 640))
        default: (view, size) = (AnyView(SettingsView()), NSSize(width: 940, height: 700))
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        // cacheDisplay doesn't include the window background, so draw it in the view.
        window.contentView = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        window.setFrameOrigin(NSPoint(x: -3000, y: -3000))
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let content = window.contentView!
            let image = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
            content.cacheDisplay(in: content.bounds, to: image)
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arguments[1]))
            exit(0)
        }
        app.run()
        exit(0)
    }
}

extension RestoreView {
    /// Sample state for `--render restore <file> [form|restoring|waitingForLogout|done|failed]`.
    static func previewState(_ phase: String?) -> RestoreState? {
        guard let phase, let phase = RestoreState.Phase(rawValue: phase) else { return nil }
        return RestoreState(phase: phase, user: "me", uid: 501, home: "/Users/me", snapshot: "host/old-mac/2026-11-12T08:00:00Z",
                            archive: "me.pxar", progress: 0.42,
                            message: phase == .failed ? "The Mac restarted while the home folder was being restored. Start the restore again." : nil,
                            notes: ["21,781 files are now owned by your account on this Mac (uid 503 on the old Mac, 501 here).",
                                    "Sharing permissions that named you on the old Mac now name your account here (1 item).",
                                    "iCloud Drive and other cloud storage were left out. They sync again once you sign in."])
    }
}

extension LoginItemsView {
    /// Sample state for `--render login-items <file> [items|none|unavailable|not-allowed]`:
    /// every kind of row, or one of the messages.
    @MainActor static func preview(_ variant: String?) -> (request: LoginItemsRequest, model: LoginItemsModel) {
        let model = LoginItemsModel()
        let raycast = LoginItem(name: "Raycast", bundleID: "com.raycast.macos", path: "/Applications/Raycast.app")
        let calculator = LoginItem(name: "Calculator", bundleID: "com.apple.calculator", path: "/Applications/Calculator.app")
        let gone = LoginItem(name: "Flux", bundleID: "org.herf.Flux.missing", path: "/Applications/Flux.app")
        switch variant {
        case "none": model.recorded = .none
        case "unavailable": model.recorded = .unavailable(LoginItems.reason(.notAsked)!)
        default:
            model.recorded = .items([raycast, calculator, gone])
            model.current = [raycast]
            // Calculator moved to /System/Applications; it's found by bundle ID.
            model.installed = [raycast: URL(fileURLWithPath: "/Applications/Raycast.app"),
                               calculator: URL(fileURLWithPath: "/System/Applications/Calculator.app")]
            model.permission = variant == "not-allowed" ? .notAsked : .granted
        }
        return (LoginItemsRequest(snapshot: "host/old-mac/2026-11-12T08:00:00Z", hasSettings: variant != "none"), model)
    }
}

/// `PBSMackup --shot settings|timeline <file.png> [server|key]` starts the app normally, opens
/// the window, saves a screenshot of it and quits.
/// PBS_MACKUP_RENDER_OPEN: folder for the Backups window to show (`me.pxar/Documents`).
/// PBS_MACKUP_RENDER_WAIT: seconds to wait for content (default 6).
enum Shot {
    static let request: (window: String, file: String)? = {
        let arguments = CommandLine.arguments
        guard let at = arguments.firstIndex(of: "--shot"), arguments.count > at + 2 else { return nil }
        return (arguments[at + 1], arguments[at + 2])
    }()

    /// Called once by the menu bar item, the first view on screen.
    @MainActor static func take(_ open: OpenWindowAction) {
        guard let request else { return }
        open(id: request.window)
        NSApp.activate(ignoringOtherApps: true)
        let wait = Double(ProcessInfo.processInfo.environment["PBS_MACKUP_RENDER_WAIT"] ?? "") ?? 6
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            let window = NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.hasPrefix(request.window) == true }
            guard let window, let image = picture(of: window) else { print("no picture of \(request.window)"); exit(1) }
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: request.file))
            exit(0)
        }
    }

    /// Screenshot of the window with frame and shadow (no permission needed for own windows).
    /// `CGWindowListCreateImage` is gone from the SDK but still exists at runtime, hence dlsym.
    private static func picture(of window: NSWindow) -> CGImage? {
        typealias Function = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let including: UInt32 = 1 << 3, bestResolution: UInt32 = 1 << 3
        return unsafeBitCast(symbol, to: Function.self)(.null, including, UInt32(window.windowNumber), bestResolution)?
            .takeRetainedValue()
    }
}

#else

/// Release stub: views check `Render.active`, which is always false here.
enum Render {
    static let active = false
}

#endif
