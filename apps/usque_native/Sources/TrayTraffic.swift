import AppKit

extension Session {
    var menuRate: String {
        guard connected, let stats = raw.message(6) else { return "—" }
        let down = byteRate(Double(stats.int(5)), compact: true)
        let up = byteRate(Double(stats.int(4)), compact: true)
        return "↓ \(down)  ↑ \(up)"
    }
}

enum TrayIcon {
    static func image(connected: Bool) -> NSImage {
        let logo = NSImage(named: "TrayLogo")
        let image = NSImage(size: NSSize(width: 22, height: 20), flipped: false) { _ in
            logo?.draw(in: NSRect(x: 0, y: 1.5, width: 16, height: 17))
            let dot = NSBezierPath(ovalIn: NSRect(x: 17, y: 3, width: 4.5, height: 4.5))
            NSColor.black.set()
            if connected { dot.fill() } else { dot.stroke() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Usque Native"
        return image
    }
}

import SwiftUI

struct TraySummary: View {
    @ObservedObject var store: Store
    @State private var today = "—"

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text("Usque").fontWeight(.semibold)
                Spacer()
                Circle().fill(store.session.connected ? Color.green : .secondary).frame(width: 7, height: 7)
                Text("WARP · " + store.session.label).foregroundStyle(.secondary)
            }
            HStack {
                Text(store.session.menuRate)
                Spacer()
                Text(L("今天") + " " + today).foregroundStyle(.secondary)
            }.font(.system(size: 12)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            let samples = store.samples
            Canvas { context, size in
                guard samples.count > 1 else { return }
                let peak = max(1, samples.map { max($0.down, $0.up) }.max() ?? 1)
                for upload in [true, false] {
                    var path = Path()
                    for (index, sample) in samples.enumerated() {
                        let rate = upload ? sample.up : sample.down
                        let x = size.width * Double(60 - samples.count + index) / 59
                        let y = 1 + (size.height - 2) * (1 - rate / peak)
                        if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                        else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    context.stroke(path, with: .color(upload ? .purple : .blue), lineWidth: 1.6)
                }
            }.frame(height: 30).accessibilityLabel(L("最近 60 秒"))
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .frame(width: 352, height: 90)
        .task(id: store.accountID) {
            today = "—"
            #if !UI_CHECK
            let profile = store.accountID
            while !Task.isCancelled, let engine = store.engine, !profile.isEmpty {
                let report = try? await TrafficReport.load(engine: engine, profile: profile, period: .today)
                guard !Task.isCancelled, profile == store.accountID, engine === store.engine else { return }
                today = report?.bytes.map { TrafficSize(Double($0.total)).label } ?? "—"
                try? await Task.sleep(for: .seconds(10))
            }
            #endif
        }
    }
}
