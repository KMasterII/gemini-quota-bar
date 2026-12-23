import AppKit
import SwiftUI
import OSLog

@MainActor
final class MenuController: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let state = MenuState()
    private lazy var viewport = PanelViewport(state: state, onRefresh: onRefresh)
    private let onRefresh: () -> Void
    private static let usualPanelSize = NSSize(width: 352, height: 403)
    private var animationTimer: Timer?
    private var transition: Fade?

    private struct Fade {
        let start = ProcessInfo.processInfo.systemUptime
        let from: CGFloat
        let to: CGFloat
        let closing: Bool

        var duration: TimeInterval { closing ? 0.20 : 0.26 }
        func opacity(at progress: Double) -> CGFloat {
            let eased = progress * progress * (3 - 2 * progress)
            return from + (to - from) * eased
        }
    }
    init(onRefresh: @escaping () -> Void) {
        self.onRefresh = onRefresh
        super.init()
        let controller = NSViewController()
        controller.view = viewport
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = controller
        popover.delegate = self
        if let button = item.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.image = Brand.menuIcon()
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        updateButton()
    }

    func update(_ snapshot: QuotaSnapshot, fetching: Bool) {
        state.snapshot = snapshot
        state.fetching = fetching
        updateButton()
        viewport.update(snapshot)
    }

    func refreshDisplay() {
        updateButton()
        if let snapshot = state.snapshot {
            viewport.update(snapshot)
        }
    }

    @objc private func toggle(_ button: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? button.window?.screen
        sizeContent(on: screen, scrollToTop: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        viewport.window?.makeKey()
    }

    private func sizeContent(on screen: NSScreen?, scrollToTop: Bool) {
        let availableHeight = (screen ?? NSScreen.main).map {
            let top = min($0.visibleFrame.maxY, $0.frame.maxY - NSStatusBar.system.thickness)
            return max(1, top - $0.visibleFrame.minY - 36)
        } ?? Self.usualPanelSize.height
        let size = NSSize(width: Self.usualPanelSize.width, height: min(Self.usualPanelSize.height, availableHeight))
        if viewport.frame.size != size { viewport.setFrameSize(size) }
        if popover.contentViewController?.preferredContentSize != size {
            popover.contentViewController?.preferredContentSize = size
        }
        if popover.contentSize != size { popover.contentSize = size }
        if scrollToTop { viewport.scrollToTop() }
    }

    private func startFade(in window: NSWindow, closing: Bool) {
        stopTransition()
        // Animate the displayed window. The layout always has its full open size.
        if !closing { window.alphaValue = 0.12 }
        transition = Fade(from: window.alphaValue, to: closing ? 0 : 1, closing: closing)
        let timer = Timer(timeInterval: 1.0 / 60.0, target: self, selector: #selector(advanceTransition),
                          userInfo: nil, repeats: true)
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func advanceTransition() {
        guard let transition, let window = viewport.window else {
            stopTransition()
            return
        }
        let progress = min(1, (ProcessInfo.processInfo.systemUptime - transition.start) / transition.duration)
        window.alphaValue = transition.opacity(at: progress)
        if progress >= 1 {
            stopTransition()
            if transition.closing { popover.close() }
        }
    }

    private func stopTransition() {
        animationTimer?.invalidate()
        animationTimer = nil
        transition = nil
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        guard let window = viewport.window, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        if transition?.closing != true { startFade(in: window, closing: true) }
        return false
    }

    func popoverDidShow(_ notification: Notification) {
        guard let window = viewport.window else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.alphaValue = 1
        } else {
            startFade(in: window, closing: false)
        }
        let size = viewport.bounds.size
        Logger(subsystem: "io.github.kmasterii.GeminiQuotaBar", category: "menu")
            .notice("Opened quota panel: content=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)")
    }

    func popoverDidClose(_ notification: Notification) {
        stopTransition()
        viewport.window?.alphaValue = 1
    }

    private func updateButton() {
        let current = state.snapshot
        let short = QuotaDisplay.percent(current?.fiveHour)
        let week = QuotaDisplay.percent(current?.weekly)
        let hasNumbers = short != nil || week != nil
        let old = hasNumbers && (current?.isCached == true || QuotaDisplay.isOld(current?.updatedAt))
        item.button?.title = " \(short ?? "—") | \(week ?? "—")" + (old ? " ◷" : "")
        let hint = "五小时剩余 \(short ?? "未知")，每周剩余 \(week ?? "未知")" + (old ? "（上次读数）" : "")
        item.button?.toolTip = "Gemini 额度 · " + hint
        item.button?.setAccessibilityLabel("Gemini 额度，" + hint)
    }

}

@MainActor
private final class MenuState: ObservableObject {
    @Published var snapshot: QuotaSnapshot?
    @Published var fetching = false
}

private enum QuotaDisplay {
    static let blue = Color(red: 0.24, green: 0.49, blue: 0.95)
    static let cyan = Color(red: 0.27, green: 0.69, blue: 0.95)
    static let gold = Color(red: 0.93, green: 0.68, blue: 0.24)
    static let coral = Color(red: 0.93, green: 0.40, blue: 0.35)

    static func fraction(_ window: QuotaWindow?) -> Double? {
        guard let window, let value = window.remaining,
              value.isFinite, (0...1).contains(value),
              window.resetsAt.map({ $0.addingTimeInterval(60) > Date() }) ?? true else { return nil }
        return value
    }

    static func percent(_ window: QuotaWindow?) -> String? {
        guard let value = fraction(window) else { return nil }
        if value > 0 && value < 0.01 { return "<1%" }
        if value < 1 && value > 0.99 { return ">99%" }
        return "\(Int((value * 100).rounded()))%"
    }

    static func detailPercent(_ window: QuotaWindow?) -> String? {
        guard let value = fraction(window) else { return nil }
        if value > 0 && value < 0.0001 { return "<0.01%" }
        if value < 1 && value > 0.9999 { return ">99.99%" }
        return (value * 100).formatted(.number.precision(.fractionLength(0...2))) + "%"
    }

    static func tint(_ window: QuotaWindow?) -> Color {
        guard let value = fraction(window) else { return .secondary }
        if value <= 0.1 { return coral }
        if value <= 0.25 { return gold }
        return blue
    }

    static func isOld(_ date: Date?) -> Bool {
        guard let date else { return false }
        return Date().timeIntervalSince(date) >= 1800
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "今天 HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    static func resetText(_ window: QuotaWindow?) -> String {
        guard let window else { return "暂无数据" }
        if let reset = window.resetsAt {
            return reset <= Date() ? "已过重置时间" : time(reset) + " 重置"
        }
        return "重置时间未知"
    }
}

private final class FlippedDocument: NSView {
    override var isFlipped: Bool { true }
}

private final class FlippedClip: NSClipView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PanelViewport: NSView {
    override var isFlipped: Bool { true }

    private let header: NSHostingController<PanelHeader>
    private let bodyHost: NSHostingController<PanelBody>
    private let footer: NSHostingController<PanelFooter>
    private let scroll = NSScrollView()
    private let document = FlippedDocument()

    init(state: MenuState, onRefresh: @escaping () -> Void) {
        header = NSHostingController(rootView: PanelHeader(state: state, onRefresh: onRefresh))
        bodyHost = NSHostingController(rootView: PanelBody(snapshot: state.snapshot))
        footer = NSHostingController(rootView: PanelFooter(state: state))
        super.init(frame: .zero)
        header.sizingOptions = []
        bodyHost.sizingOptions = []
        footer.sizingOptions = []
        scroll.contentView = FlippedClip()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        scroll.hasHorizontalScroller = false
        scroll.documentView = document
        document.addSubview(bodyHost.view)
        addSubview(header.view)
        addSubview(scroll)
        addSubview(footer.view)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ snapshot: QuotaSnapshot) {
        bodyHost.rootView = PanelBody(snapshot: snapshot)
        needsLayout = true
    }

    func scrollToTop() {
        layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        guard width > 0, bounds.height > 0 else { return }
        let proposal = NSSize(width: width, height: .greatestFiniteMagnitude)
        let top = ceil(header.sizeThatFits(in: proposal).height)
        let bottom = ceil(footer.sizeThatFits(in: proposal).height)
        let height = max(0, bounds.height - top - bottom)
        let offset = scroll.contentView.bounds.minY
        header.view.frame = NSRect(x: 0, y: 0, width: width, height: top)
        footer.view.frame = NSRect(x: 0, y: top + height, width: width, height: bottom)
        scroll.frame = NSRect(x: 0, y: top, width: width, height: height)

        // Measure at the full width first. A visible scroller narrows the document
        // and can add another line to a wrapped status message.
        let fullHeight = ceil(bodyHost.sizeThatFits(in: proposal).height)
        let overflow = fullHeight > height
        if scroll.hasVerticalScroller != overflow { scroll.hasVerticalScroller = overflow }
        scroll.tile()
        let documentWidth = scroll.contentSize.width
        let documentHeight = overflow
            ? ceil(bodyHost.sizeThatFits(in: NSSize(width: documentWidth, height: .greatestFiniteMagnitude)).height)
            : fullHeight
        document.setFrameSize(NSSize(width: documentWidth, height: documentHeight))
        bodyHost.view.frame = document.bounds
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, offset), max(0, documentHeight - height))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

private struct PanelHeader: View {
    @ObservedObject var state: MenuState
    let onRefresh: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: Brand.menuIcon()).resizable().interpolation(.high)
                .scaledToFit().frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Gemini 额度")
                    .font(.system(size: 18, weight: .semibold))
                Text(AntigravitySource.officialCLI.title).font(.system(size: 11))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Button(action: onRefresh) {
                Label(state.fetching ? "刷新中…" : "立即刷新", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(QuotaDisplay.blue)
            .disabled(state.fetching)
            .accessibilityLabel("刷新官方额度")
            .help("立即向官方 CLI 查询额度")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }
}

private struct PanelBody: View {
    let snapshot: QuotaSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                WindowSummary(title: "五小时剩余", window: snapshot?.fiveHour)
                Divider().frame(height: 59)
                WindowSummary(title: "每周剩余", window: snapshot?.weekly)
            }
            .padding(14)
            .background(
                LinearGradient(colors: [QuotaDisplay.blue.opacity(0.13), QuotaDisplay.cyan.opacity(0.07)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(QuotaDisplay.blue.opacity(0.15)) }

            if let models = snapshot?.models, !models.isEmpty {
                HStack {
                    Text("更多额度").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("\(models.count) 项").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .padding(.top, 16).padding(.bottom, 5)
                VStack(spacing: 0) {
                    ForEach(models.indices, id: \.self) { index in
                        ModelLine(model: models[index])
                    }
                }
            }
            if let note = snapshot?.note, !note.isEmpty {
                Text(note).font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }
}

private struct PanelFooter: View {
    @ObservedObject var state: MenuState

    var body: some View {
        VStack(spacing: 0) {
            Divider().padding(.bottom, 8)
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                    if let date = state.snapshot?.updatedAt {
                        let cached = state.snapshot?.isCached == true || QuotaDisplay.isOld(date)
                        let prefix = cached ? "上次读数" : "更新时间"
                        Text("\(prefix) · \(QuotaDisplay.time(date))")
                    } else {
                        Text(state.fetching ? "正在查询官方额度…" : "等待自动刷新")
                    }
                }
                Spacer()
                Button("退出") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderless).help("退出 Gemini 额度助手")
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }
}

private struct WindowSummary: View {
    let title: String
    let window: QuotaWindow?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text(QuotaDisplay.detailPercent(window) ?? "—")
                .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(QuotaDisplay.tint(window))
            Text(QuotaDisplay.resetText(window)).font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ModelLine: View {
    let model: ModelQuota
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(model.name).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.tail).help(model.name)
                Spacer(minLength: 0)
                Text(QuotaDisplay.detailPercent(model.quota) ?? "—")
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
            GeometryReader { space in
                let value = QuotaDisplay.fraction(model.quota) ?? 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(QuotaDisplay.tint(model.quota))
                        .frame(width: space.size.width * CGFloat(value))
                }
            }
            .frame(height: 3)
            Text(QuotaDisplay.resetText(model.quota)).font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(height: 52)
        .accessibilityElement(children: .combine)
    }
}
