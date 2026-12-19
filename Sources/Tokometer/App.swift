import SwiftUI
import Charts
import ServiceManagement

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--dump") { dump(); return }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let dark = args.contains("--dark")
            let collapsed = args.firstIndex(of: "--collapse").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                .map { Set($0.split(separator: ",").compactMap { Source(rawValue: String($0)) }) } ?? []
            let window = args.firstIndex(of: "--window").flatMap { $0 + 1 < args.count ? StatsWindow(rawValue: args[$0 + 1]) : nil }
            MainActor.assumeIsolated { snapshot(to: args[i + 1], dark: dark, collapsed: collapsed, window: window) }
            return
        }
        TokometerApp.main()
    }

    /// `--snapshot <path> [--dark] [--collapse codex,antigravity] [--window 7D]`: renders the panel to a PNG
    /// from cached data (README screenshots). Doesn't touch the app's saved settings.
    @MainActor static func snapshot(to path: String, dark: Bool, collapsed: Set<Source>, window: StatsWindow?) {
        let store = Store()
        store.loadCachedForSnapshot(collapsed: collapsed)
        if let window { store.window = window }
        // The live panel sits on the menu's material; give the image an opaque card instead,
        // and show the whole list rather than a scroll view cut mid-row.
        let card = PanelView(maxListHeight: .infinity)
            .environment(store)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
        // Render through a real window so AppKit controls draw like they do live.
        let host = NSHostingView(rootView: card)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        let size = host.bounds.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size  // 2x (Retina) pixels
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// `--dump [--days N]`: fresh scan without cache, printing per-model stats (for debugging the parsers).
    static func dump() {
        let args = CommandLine.arguments
        let days = args.firstIndex(of: "--days").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 1
        let scanner = Scanner(lookback: days * 86400, ephemeral: true)
        let t0 = Date()
        let samples = scanner.scan()
        print(String(format: "scanned in %.1fs, %d samples", Date().timeIntervalSince(t0), samples.count))
        for (key, list) in Dictionary(grouping: samples, by: \.key).sorted(by: { $0.key < $1.key }) {
            let tokens = list.reduce(0) { $0 + $1.tokens }, secs = list.reduce(0) { $0 + $1.duration }
            print(String(format: "%-36@ n=%5d  median %6.1f  aggregate %6.1f t/s", key as NSString, list.count,
                         Store.median(list.map(\.tps)), Double(tokens) / secs))
        }
    }
}

struct TokometerApp: App {
    @State private var store: Store = {
        let s = Store()
        s.start()
        return s
    }()

    var body: some Scene {
        MenuBarExtra {
            PanelView().environment(store)
        } label: {
            BarLabel().environment(store)
        }
        .menuBarExtraStyle(.window)
    }
}

struct BarLabel: View {
    @Environment(Store.self) private var store

    var body: some View {
        if let b = store.barStats {
            // Arrow when clearly off the model's usual pace (menu bar text can't be colored).
            let arrow = b.change.map { $0 <= -0.15 ? " ↓" : $0 >= 0.15 ? " ↑" : "" } ?? ""
            Text((store.showModelInBar ? "\(b.name) " : "") + "\(Int(b.tps.rounded())) t/s" + arrow)
                .monospacedDigit()
        } else {
            Image(systemName: "gauge.with.dots.needle.33percent")
        }
    }
}

struct PanelView: View {
    @Environment(Store.self) private var store
    @State private var showsSettings = false
    @State private var listHeight: CGFloat = 0
    @State private var panelHeight: CGFloat = 0
    @AppStorage("panelWidth") private var savedWidth = PanelSize.width
    @AppStorage("panelListHeight") private var savedListHeight = PanelSize.listHeight
    /// Set for snapshots, which ignore the saved size.
    var maxListHeight: CGFloat?

    var body: some View {
        @Bindable var store = store
        let stats = store.stats.filter { !store.hidden.contains($0.source) }
        let width = maxListHeight == nil ? savedWidth : PanelSize.width
        let shownHeight = min(listHeight, maxListHeight ?? min(savedListHeight, PanelSize.heightRange.upperBound))
        VStack(alignment: .leading, spacing: 10) {
            if showsSettings {
                SettingsPage { showsSettings = false }
            } else {
                HStack {
                    Text("Tokens / second").font(.headline)
                    Spacer()
                    Picker("", selection: $store.window) {
                        ForEach(StatsWindow.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 220)
                }

                if stats.isEmpty {
                    Text(store.scanning ? "Scanning logs…" : "No responses in this window.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
                }

                // Grow with content, scroll once it would get taller than the chosen height.
                ScrollView {
                    modelList(stats)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: shownHeight)
            }

            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    StatusLine()
                    if store.pinned != nil, !showsSettings {
                        Text("Bar pinned · click row to unpin").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button { showsSettings.toggle() } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless).help("Settings").accessibilityLabel("Settings")
                Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
                if !showsSettings {
                    ResizeGrip(width: $savedWidth, height: $savedListHeight,
                               shownHeight: shownHeight, contentHeight: listHeight)
                }
            }
        }
        .padding(14)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        // The menu window doesn't follow content that shrinks (folding a section left an
        // empty band), so size it ourselves.
        .background(WindowFitter(width: width, height: panelHeight))
    }

    private func modelList(_ stats: [ModelStats]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Source.allCases, id: \.self) { source in
                let rows = stats.filter { $0.source == source }
                if !rows.isEmpty {
                    let folded = store.collapsed.contains(source)
                    SectionHeader(source: source, rows: rows, folded: folded) {
                        // No animation: the menu window resizes in one step and can't track it.
                        store.toggleCollapsed(source)
                    }
                    if !folded { ForEach(rows) { ModelRow(stats: $0) } }
                }
            }
        }
    }
}

/// "Scanning…", what's wrong, or that all is well.
struct StatusLine: View {
    @Environment(Store.self) private var store

    var body: some View {
        let problems = store.health.filter { $0.problem != nil && !store.hidden.contains($0.source) }
        HStack(spacing: 5) {
            if store.importingHistory || store.scanning {
                ProgressView().controlSize(.mini)
                Text(store.importingHistory ? "Reading older logs…" : "Scanning…")
            } else if let first = problems.first {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(problems.count == 1 ? "\(first.source.label): \(first.problem!)" : "\(problems.count) tools have problems")
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Up to date")
            }
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        .help((problems.map { "\($0.source.label): \($0.problem!)" }
            + [store.lastFullScan.map { "All logs checked at \($0.formatted(date: .omitted, time: .standard)); changes are read as they happen." }]
                .compactMap { $0 }).joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }
}

enum PanelSize {
    static let width = 400.0, listHeight = 560.0
    static let widthRange = 360.0...900.0
    /// Leaves room on screen for the panel's header and footer.
    static var heightRange: ClosedRange<Double> { 120...max(120, (NSScreen.main?.visibleFrame.height ?? 800) - 180) }
}

/// Bottom-right handle: drag to resize the panel, double-click to reset.
struct ResizeGrip: View {
    @Binding var width: Double
    @Binding var height: Double
    let shownHeight: CGFloat
    let contentHeight: CGFloat

    var body: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.caption2).foregroundStyle(.secondary)
            .frame(width: 18, height: 18)
            .overlay(DragArea(
                start: { CGSize(width: width, height: shownHeight) },
                drag: { width = Double($0.width).clamped(to: PanelSize.widthRange); setHeight($0.height) },
                reset: { width = PanelSize.width; height = PanelSize.listHeight }))
            .help("Drag to resize, double-click to reset")
            .accessibilityElement()
            .accessibilityLabel("Panel height")
            .accessibilityAdjustableAction { setHeight(shownHeight + ($0 == .increment ? 100 : -100)) }
    }

    /// Once everything fits, keep the larger limit so models added later aren't cut off.
    private func setHeight(_ new: Double) {
        height = (new >= contentHeight ? max(height, new) : new).clamped(to: PanelSize.heightRange)
    }
}

/// AppKit mouse tracking: a SwiftUI drag gesture stops once the pointer leaves the menu window.
private struct DragArea: NSViewRepresentable {
    let start: () -> CGSize
    let drag: (CGSize) -> Void
    let reset: () -> Void

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) { view.area = self }

    final class Area: NSView {
        var area: DragArea?
        private var from = (mouse: NSPoint.zero, size: CGSize.zero)

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { area?.reset(); return }
            from = (NSEvent.mouseLocation, area?.start() ?? .zero)
        }
        override func mouseDragged(with event: NSEvent) {
            // Screen coordinates: the window moves under the pointer while resizing.
            let mouse = NSEvent.mouseLocation
            area?.drag(CGSize(width: from.size.width + mouse.x - from.mouse.x,
                              height: from.size.height + from.mouse.y - mouse.y))
        }
    }
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double { min(max(self, range.lowerBound), range.upperBound) }
}

/// Resizes the hosting window so its content area is exactly `width` × `height`, keeping the
/// top left corner fixed (the menu bar panel hangs from the top).
struct WindowFitter: NSViewRepresentable {
    let width: CGFloat
    let height: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let width = width, height = height
        DispatchQueue.main.async {
            guard height > 0, let window = view.window else { return }
            let frame = window.frame
            let content = window.contentRect(forFrameRect: frame)
            let delta = height - content.height, widthDelta = width - content.width
            guard abs(delta) > 0.5 || abs(widthDelta) > 0.5 else { return }
            window.setFrame(NSRect(x: frame.minX, y: frame.minY - delta,
                                   width: frame.width + widthDelta, height: frame.height + delta), display: true)
        }
    }
}

/// Provider header; click to fold or unfold its models. Folded, it summarizes them in one line.
struct SectionHeader: View {
    let source: Source
    let rows: [ModelStats]
    let folded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(folded ? 0 : 90))
                    .frame(width: 8)
                Text(source.label.uppercased())
                Spacer()
                if folded, let top = rows.max(by: { $0.recent < $1.recent }) {
                    Text("\(rows.count) model\(rows.count == 1 ? "" : "s") · \(top.name) \(Int(top.recent.rounded())) t/s")
                        .monospacedDigit().lineLimit(1)
                }
            }
            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.top, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folded ? "Show \(source.label) models" : "Hide \(source.label) models")
    }
}

struct ModelRow: View {
    @Environment(Store.self) private var store
    let stats: ModelStats

    var body: some View {
        let pinned = store.pinned == stats.key
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(stats.name).font(.system(.body, weight: .medium)).lineLimit(1)
                    if pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.tint) }
                }
                Text("med \(fmt(stats.median)) · p90 \(fmt(stats.p90)) · n=\(stats.count)")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                Text((stats.requested.map { "requested \($0) · " } ?? "") + "\(compact(stats.tokens)) tokens · \(ago(stats.lastSeen))")
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Sparkline(points: stats.points).frame(width: 80, height: 28)
            VStack(alignment: .trailing, spacing: 0) {
                Text(fmt(stats.recent)).font(.title3.weight(.semibold)).monospacedDigit()
                Text("t/s").font(.caption2).foregroundStyle(.secondary)
                if let change = stats.change { ChangeBadge(change: change) }
            }
            .frame(width: 56, alignment: .trailing)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(pinned ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
        .contentShape(Rectangle())
        .onTapGesture { store.pinned = pinned ? nil : stats.key }
        .help("Big number: median of last 5 responses; % is versus this model's usual (7-day median). Click to pin to the menu bar.")
    }

    private func fmt(_ v: Double) -> String { v >= 100 ? String(Int(v.rounded())) : String(format: "%.1f", v) }
    private func compact(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6) : n >= 1000 ? String(format: "%.1fk", Double(n) / 1e3) : "\(n)"
    }
    private func ago(_ t: Double) -> String {
        let d = Date().timeIntervalSince1970 - t
        if d < 60 { return "just now" }
        if d < 3600 { return "\(Int(d / 60))m ago" }
        if d < 86400 { return "\(Int(d / 3600))h ago" }
        return "\(Int(d / 86400))d ago"
    }
}

/// Recent speed versus the model's usual: "↓18%" in orange/red when slower, green when faster.
struct ChangeBadge: View {
    let change: Double

    var body: some View {
        let pct = Int((change * 100).rounded())
        Text(abs(pct) < 5 ? "usual" : "\(pct < 0 ? "↓" : "↑")\(abs(pct))%")
            .font(.caption2.weight(.medium)).monospacedDigit()
            .foregroundStyle(color)
    }

    private var color: Color {
        switch change {
        case ..<(-0.25): return .red
        case ..<(-0.10): return .orange
        case 0.10...: return .green
        default: return .secondary
        }
    }
}

struct Sparkline: View {
    let points: [Double]

    var body: some View {
        Chart(Array(points.enumerated()), id: \.offset) { i, v in
            LineMark(x: .value("i", i), y: .value("tps", v))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .chartYScale(domain: 0...max(points.max() ?? 1, 1))
    }
}
