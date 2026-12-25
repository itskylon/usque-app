// Build instead of App.swift. No engine startup, account discovery or WARP operations.
import AppKit
import SwiftUI

@main @MainActor final class MeshPreview: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    static func main() {
        let app = NSApplication.shared
        let delegate = MeshPreview()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = Store()
        store.section = .mesh
        #if MESH_FIXTURES
        let model = Mesh.shared
        #endif
        let env = ProcessInfo.processInfo.environment
        let capture = env["MESH_CAPTURE"]
        let dark = env["MESH_THEME"] != "light"
        let width: CGFloat = env["MESH_NARROW"] == nil ? 1110 : 976
        let height: CGFloat = capture?.contains("Login") == true ? 654 : 804
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 976, height: 616)
        window.center()
        if let capture {
            UserDefaults.standard.set("zh-Hans", forKey: AppLanguage.preference)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            #if MESH_FIXTURES
            let local = MeshDevice(Name: "Mac mini", IP: "100.76.28.12", OS: "macOS", Online: true, Seen: 0)
            model.local = local
            model.peers = [
                MeshDevice(Name: "Kevin 的 iPhone", IP: "100.96.14.23", OS: "iOS", Online: true, Seen: 0),
                MeshDevice(Name: "MacBook Pro", IP: "100.84.32.56", OS: "macOS", Online: true, Seen: 0),
                MeshDevice(Name: "Home NAS", IP: "100.107.5.81", OS: "Linux", Online: true, Seen: 0),
                MeshDevice(Name: "Office PC", IP: "100.88.60.17", OS: "Windows", Online: false, Seen: 0)]
            model.previewShare(enabled: capture.contains("Active"))
            for i in 0..<3 {
                let ms = [12.0,6.0,68.0][i]
                model.probes[model.peers[i].IP] = MeshProbe(path: i == 2 ? "relay" : "direct", region: i == 2 ? "hkg" : "",
                    samples: [0,1,-1,0,1,-2,-1,0,0,1,2,0,1,-1,0].map { ms + Double($0) })
            }
            #endif
            window.contentView = NSHostingView(rootView: ZStack {
                Shell(store: store)
                    .blur(radius: capture.contains("Relay") ? 4 : 0)
                #if MESH_FIXTURES
                if capture.contains("Relay") {
                    Color.black.opacity(0.36)
                    MeshDetail(device: model.peers[2], local: local).background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
                }
                #endif
            }.frame(width: width, height: height))
            window.layoutIfNeeded()
            window.displayIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now()+0.65) { [self] in
                let surface = window.contentView!.superview!
                let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds)!
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: capture))
                exit(0)
            }
        } else {
            window.contentView = NSHostingView(rootView: ScrollView {
                MeshPage(owned: false).padding(22)
            }.background(Color(nsColor: .windowBackgroundColor)))
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
