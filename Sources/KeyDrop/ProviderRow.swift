import AppKit
import SwiftUI
import KeyDropCore

/// LazyVStack 只负责行的创建和定位；一行中的文本、按钮和模型格条不再建立独立的 SwiftUI 属性图。
struct NativeHistoryRow: NSViewRepresentable {
    let row: HistoryRow
    let requestDelete: () -> Void

    func makeNSView(context: Context) -> ProviderRowView { ProviderRowView() }

    func updateNSView(_ view: ProviderRowView, context: Context) {
        view.configure(row, requestDelete: requestDelete)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProviderRowView, context: Context) -> NSSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 800
        return NSSize(width: width, height: nsView.height(for: width))
    }

    static func dismantleNSView(_ view: ProviderRowView, coordinator: ()) { view.closeTransientUI() }
}

enum ProviderRowAction: Hashable {
    case copyID, tags, probe, verify, copyCurl, copyMenu, refresh, sync, launch, edit, delete, reimport
}

/// 菜单内容在用户打开时生成，滚动/布局过程只创建小尺寸原生按钮。
final class ProviderActionButton: NSView {
    var perform: (() -> Void)?
    var makeMenu: (() -> NSMenu)?
    var opensMenuOnHold = false
    private static let renderedSymbols: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()
    var title = "" { didSet { if oldValue != title { needsDisplay = true } } }
    var image: NSImage? { didSet { if oldValue !== image { needsDisplay = true } } }
    var font = NSFont.systemFont(ofSize: 12) { didSet { needsDisplay = true } }
    var contentTintColor = NSColor.secondaryLabelColor { didSet { needsDisplay = true } }
    var imagePosition: NSControl.ImagePosition = .imageOnly
    var alignment: NSTextAlignment = .center
    var lineBreakMode: NSLineBreakMode = .byTruncatingMiddle
    var isEnabled = true { didSet { if oldValue != isEnabled { needsDisplay = true } } }
    private var pressed = false
    private var progress: NSProgressIndicator?

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }
    @objc func performClick(_ sender: Any?) { if isEnabled { perform?() } }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        pressed = true; needsDisplay = true
        defer { pressed = false; needsDisplay = true }
        let holdDeadline = opensMenuOnHold && makeMenu != nil ? Date(timeIntervalSinceNow: 0.45) : Date.distantFuture
        var canOpenMenu = holdDeadline != .distantFuture
        while isEnabled {
            guard let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged],
                                              until: canOpenMenu ? holdDeadline : .distantFuture,
                                              inMode: .eventTracking, dequeue: true) else {
                if canOpenMenu && pressed { showMenu() }
                break
            }
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            pressed = inside; needsDisplay = true
            if !inside { canOpenMenu = false }
            if next.type == .leftMouseUp { if inside { performClick(nil) }; break }
        }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) }
        else if event.keyCode == 125 && makeMenu != nil { showMenu() }
        else { super.keyDown(with: event) }
    }
    func showMenu() {
        guard isEnabled, let menu = makeMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 3), in: self)
    }
    override func rightMouseDown(with event: NSEvent) {
        if makeMenu != nil { showMenu() } else { super.rightMouseDown(with: event) }
    }
    override func accessibilityPerformShowMenu() -> Bool {
        guard isEnabled, makeMenu != nil else { return false }
        showMenu()
        return true
    }
    func setRunning(_ running: Bool) {
        if running, progress == nil {
            let indicator = NSProgressIndicator(frame: NSRect(x: 1, y: 2, width: 14, height: 14))
            indicator.style = .spinning
            indicator.controlSize = .small
            indicator.isDisplayedWhenStopped = false
            addSubview(indicator)
            progress = indicator
        }
        if running { progress?.startAnimation(nil); image = nil } else { progress?.stopAnimation(nil) }
    }
    override func draw(_ dirtyRect: NSRect) {
        let tint = contentTintColor.withAlphaComponent(isEnabled ? (pressed ? 0.55 : 1) : 0.45)
        var x: CGFloat = 0
        if let image, imagePosition != .noImage {
            let size = image.size
            let rect = NSRect(x: imagePosition == .imageOnly ? (bounds.width - size.width) / 2 : 0,
                              y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
            renderedSymbol(image, tint: contentTintColor).draw(in: rect, from: .zero, operation: .sourceOver,
                                                              fraction: isEnabled ? (pressed ? 0.55 : 1) : 0.45,
                                                              respectFlipped: true, hints: nil)
            x = size.width + 3
        }
        if imagePosition != .imageOnly, !title.isEmpty {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = lineBreakMode
            paragraph.alignment = alignment
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: tint, .paragraphStyle: paragraph]
            let rect = NSRect(x: x, y: (bounds.height - ceil(font.ascender - font.descender)) / 2,
                              width: max(0, bounds.width - x), height: bounds.height)
            (title as NSString).draw(in: rect, withAttributes: attributes)
        }
        if window?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3).stroke()
        }
    }
    // 同一符号/颜色/屏幕倍率只光栅化一次，避免滚动重绘反复求解 SF Symbol 的外观和路径。
    func renderedSymbol(_ image: NSImage, tint: NSColor) -> NSImage {
        let color = tint.usingColorSpace(.deviceRGB) ?? .black
        let scale = window?.backingScaleFactor ?? 2
        let key = "\(ObjectIdentifier(image))-\(color)-\(scale)" as NSString
        if let cached = Self.renderedSymbols.object(forKey: key) { return cached }
        guard let configured = image.withSymbolConfiguration(.init(paletteColors: [color.withAlphaComponent(1)])),
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: max(1, Int(ceil(image.size.width * scale))),
                    pixelsHigh: max(1, Int(ceil(image.size.height * scale))),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return image }
        // 必须先设置逻辑尺寸再创建 context，Retina CTM 才会按倍率绘制完整图标。
        bitmap.size = image.size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        configured.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .sourceOver,
                        fraction: color.alphaComponent, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        let rendered = NSImage(size: image.size)
        rendered.addRepresentation(bitmap)
        Self.renderedSymbols.setObject(rendered, forKey: key)
        return rendered
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

private final class ProviderMenuItem: NSMenuItem {
    private let perform: () -> Void
    init(_ title: String, symbol: String? = nil, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { perform() }
}

private final class ProviderTagView: NSView {
    let label = NSTextField(labelWithString: "")
    init(_ value: String) {
        super.init(frame: .zero)
        label.stringValue = value
        label.font = .systemFont(ofSize: 9, weight: .medium)
        label.textColor = .controlAccentColor
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
        toolTip = "Provider 标签：" + value
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); label.frame = bounds.insetBy(dx: 5, dy: 2) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.11).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

final class ProviderModelRowView: NSView {
    let copyButton = ProviderActionButton()
    let strip = CompactMonitorStripView()
    let uptimeLabel = NSTextField(labelWithString: "")
    private var hasUptime = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        copyButton.imagePosition = .imageLeft
        copyButton.alignment = .left
        copyButton.lineBreakMode = .byTruncatingMiddle
        copyButton.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        uptimeLabel.font = .monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        uptimeLabel.alignment = .right
        for view in [copyButton, strip, uptimeLabel] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func configure(entry: HistoryEntry, model: String, app: String?, onCopy: @escaping (String) -> Void) {
        let name = CCSwitchWriter.copyModelName(for: entry, model: model)
        copyButton.title = name
        copyButton.image = ProviderRowView.symbol("doc.on.doc", size: 10)
        copyButton.contentTintColor = ProviderRowView.green
        copyButton.setAccessibilityLabel("复制模型 " + name)
        copyButton.toolTip = "点击复制，去 \(app ?? "AI 客户端") /model 粘贴即可唯一定位"
        copyButton.perform = { onCopy(model) }
        let requiresSpecializedProbe = Core.isNonChatModel(model)
        let log = entry.isDSHOnly || requiresSpecializedProbe ? [] : entry.modelProbeLog?[model] ?? []
        let context = "\(entry.name ?? "Provider") · \(entry.id.prefix(8)) · \(model)"
            + (requiresSpecializedProbe ? " · 需对应接口验证；文本探测记录不代表图片、音频或视频能力" : "")
        strip.configure(log: log, slots: 14, cellWidth: 6, height: 14, providerContext: context)
        if requiresSpecializedProbe {
            strip.toolTip = context
        } else {
            strip.toolTip = context + (log.isEmpty ? " · 尚无探测记录" : " · 绿=通过 <3s，橙=通过 3–8s，紫=通过 ≥8s，蓝=通过但无耗时，红=上游或 CPA 链路失败")
        }
        let uptime = MonitorPresentation.uptimePercent(log)
        hasUptime = !requiresSpecializedProbe && uptime != nil
        uptimeLabel.isHidden = !hasUptime
        if let uptime, hasUptime {
            uptimeLabel.stringValue = "\(uptime)%"
            uptimeLabel.textColor = uptime >= 95 ? ProviderRowView.green : (uptime >= 80 ? .systemOrange : .systemRed)
            uptimeLabel.toolTip = context + " · 已采样探测通过率 \(uptime)%（CPA 链路失败计为失败）"
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let right = bounds.width - (hasUptime ? 42 : 0)
        strip.frame = NSRect(x: max(0, right - 123), y: 1, width: 123, height: 14)
        uptimeLabel.frame = NSRect(x: bounds.width - 34, y: 1, width: 34, height: 14)
        copyButton.frame = NSRect(x: 0, y: 0, width: max(0, strip.frame.minX - 8), height: 16)
    }
}

final class ProviderRowView: NSView {
    static let green = NSColor(red: 0.22, green: 0.58, blue: 0.40, alpha: 1)
    private static let orange = NSColor(red: 0.85, green: 0.55, blue: 0.15, alpha: 1)
    private static let red = NSColor(red: 0.86, green: 0.28, blue: 0.24, alpha: 1)
    private static var symbols: [String: NSImage] = [:]
    static func symbol(_ name: String, size: CGFloat = 12) -> NSImage? {
        let key = "\(name)-\(size)"
        if let image = symbols[key] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
        symbols[key] = image
        return image
    }

    private var row: HistoryRow?
    private var requestDelete: (() -> Void)?
    private var toolbarActions: [ProviderRowAction] = []
    private(set) var buttons: [ProviderRowAction: ProviderActionButton] = [:]
    private(set) var modelRows: [ProviderModelRowView] = []
    private let summary = NSTextField(labelWithString: "")
    private let availability = NSTextField(wrappingLabelWithString: "")
    private let metadata = NSTextField(labelWithString: "")
    private let disabledNote = NSTextField(wrappingLabelWithString: "")
    private let credentials = NSTextField(wrappingLabelWithString: "")
    private let modelListStatus = NSTextField(wrappingLabelWithString: "")
    private let modelStatus = NSTextField(wrappingLabelWithString: "")
    private let deletedLabel = NSTextField(labelWithString: "已删")
    private var tags: [ProviderTagView] = []
    private var tagValues: [String] = []
    private var dotColor = NSColor.secondaryLabelColor
    private var tagPopover: NSPopover?
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var measuredWidth: CGFloat?
    private var measuredHeight: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        summary.font = .systemFont(ofSize: 12.5, weight: .semibold)
        summary.lineBreakMode = .byTruncatingMiddle
        availability.font = .systemFont(ofSize: 9.5)
        for label in [metadata, disabledNote, credentials, modelListStatus, modelStatus, deletedLabel] {
            label.font = .systemFont(ofSize: 10)
            label.textColor = .secondaryLabelColor
        }
        availability.textColor = .secondaryLabelColor
        for label in [summary, availability, metadata, disabledNote, credentials, modelListStatus, modelStatus, deletedLabel] {
            addSubview(label)
        }
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func configure(_ row: HistoryRow, requestDelete: @escaping () -> Void) {
        self.row = row
        self.requestDelete = requestDelete
        let entry = row.entry
        let active = entry.status == "active"
        let context = "\(entry.name ?? "Provider") · \(entry.id.prefix(8))"
        let testable = !entry.isDSHOnly && active && entry.url != nil && Core.shared.extractKey(entry) != nil
        let launch = Self.launch(for: entry)
        summary.stringValue = entry.summary
        let state = entry.availability
        availability.stringValue = state == .inactive ? "" : state.label
        availability.isHidden = state == .inactive
        switch state {
        case .available, .proxyAvailable: dotColor = NSColor(red: 0.28, green: 0.68, blue: 0.42, alpha: 1)
        case .partial, .retry, .quota, .chainError, .syncError, .poolPartial: dotColor = NSColor(red: 0.93, green: 0.68, blue: 0.20, alpha: 1)
        case .error, .dead: dotColor = Self.red
        case .probeDisabled, .dshOnly, .unverified, .reachable, .chainUnverified, .inactive: dotColor = .secondaryLabelColor
        }
        availability.toolTip = context + "\n" + state.label + (entry.displayHealthDetail.map { "\n" + String($0.prefix(240)) } ?? "")
        metadata.stringValue = "\(entry.timeStr) · \(entry.format) · \(entry.keyMasked)"
        if entry.targets.contains("dsh") { metadata.stringValue += " · DSH" }
        if entry.currentCPAResult == false { metadata.stringValue += " · CPA 链路 ✗" }
        if let ms = entry.latencyMs, ms.isFinite, ms >= 0, entry.healthColor.ok {
            metadata.stringValue += String(format: " · %.1fs", ms / 1000)
        }
        if let badge = MonitorPresentation.cpaBadgeLabel(entry) { metadata.stringValue += " · " + badge }
        if let at = entry.healthAt { metadata.stringValue += " · " + HistoryRow.healthAgeStr(at) }
        let details = entry.richTooltip
        metadata.toolTip = details
        disabledNote.stringValue = "已禁用所有探测 · 下方采样为历史结果"
        disabledNote.isHidden = entry.isProbeEnabled
        credentials.stringValue = entry.credentialStatusLabel ?? ""
        credentials.isHidden = credentials.stringValue.isEmpty
        modelListStatus.stringValue = entry.modelListStatusLabel ?? ""
        modelListStatus.isHidden = modelListStatus.stringValue.isEmpty
        modelStatus.stringValue = entry.configuredModels.isEmpty ? "" : entry.upstreamModelStatusLabel
        modelStatus.isHidden = modelStatus.stringValue.isEmpty
        toolTip = details
        deletedLabel.isHidden = active

        for button in buttons.values { button.isHidden = true }
        let id = button(.copyID, label: "复制完整 ID", symbol: nil, enabled: true) { [weak self] in
            guard let row = self?.row else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(row.entry.id, forType: .string)
            row.onCopyId(row.entry.id)
        }
        id.title = String(entry.id.prefix(8))
        id.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        id.contentTintColor = .secondaryLabelColor
        id.imagePosition = .noImage
        id.alignment = .left
        let tagButton = button(.tags, label: entry.tags.isEmpty ? "添加 Provider 标签" : "管理 Provider 标签",
                               symbol: entry.tags.isEmpty ? "tag" : "tag.fill", enabled: !row.busy) { [weak self] in self?.showTags() }
        tagButton.identifier = NSUserInterfaceItemIdentifier("provider-tags-button")
        tagButton.contentTintColor = entry.tags.isEmpty ? .secondaryLabelColor : .controlAccentColor
        if tagValues != entry.tags {
            tagValues = entry.tags
            for tag in tags { tag.removeFromSuperview() }
            tags = entry.tags.prefix(3).map { ProviderTagView($0) }
            if entry.tags.count > 3 { tags.append(ProviderTagView("+\(entry.tags.count - 3)")) }
            for tag in tags { addSubview(tag) }
        }
        toolbarActions = []
        if active {
            if entry.url != nil && !entry.isDSHOnly {
                add(.probe, label: entry.isProbeEnabled ? "停止此 provider 探测" : "恢复此 provider 探测",
                    symbol: entry.isProbeEnabled ? "pause.circle" : "eye.slash", enabled: !row.probeChanging,
                    running: row.probeChanging,
                    help: row.probeChanging ? "正在保存探测状态，Provider 记录不会删除" : (entry.isProbeEnabled ? "停止此 provider 的自动探测；Provider 记录仍保留" : "恢复此 provider 的探测；不会删除历史记录")) { [weak self] in
                    guard let row = self?.row else { return }; row.onSetProbeEnabled(row.entry.id, !row.entry.isProbeEnabled)
                }
            }
            if testable {
                let verify = add(.verify, label: VerifyPresentation.actionLabel, symbol: "checkmark.seal",
                                 enabled: !row.verifyRunning && !row.busy && entry.isProbeEnabled,
                                 running: row.verifyRunning, help: VerifyPresentation.tooltip(entry: entry, latest: row.verifyVerdict)) { [weak self] in
                    guard let row = self?.row else { return }; row.onVerify(row.entry.id)
                }
                verify.contentTintColor = entry.isProbeEnabled ? VerifyPresentation.color(row.verifyVerdict).map { NSColor($0) } ?? .secondaryLabelColor : .tertiaryLabelColor
                let copy = add(.copyCurl, label: "复制 curl", symbol: "terminal", enabled: !row.busy,
                               help: "点击复制可运行的 curl；长按、右侧箭头或右键选择复制 BaseURL / API Key / 模型名") { [weak self] in self?.row?.onCopyCurl() }
                copy.makeMenu = { [weak self] in self?.copyMenu() ?? NSMenu() }
                copy.opensMenuOnHold = true
                let menu = add(.copyMenu, label: "选择复制内容", symbol: "chevron.down", enabled: !row.busy) { [weak self] in self?.buttons[.copyMenu]?.showMenu() }
                menu.makeMenu = { [weak self] in self?.copyMenu() ?? NSMenu() }
                let refresh = add(.refresh, label: MonitorPresentation.refreshActionLabel, symbol: "arrow.clockwise",
                                  enabled: !row.refreshing && !row.busy && entry.isProbeEnabled, running: row.refreshing,
                                  help: !entry.isProbeEnabled ? "此 provider 已禁用探测，请先开启「允许探测」" : (row.refreshing ? "测试中…" : "可用性重测：验证上游和适用的 CPA 链路，并更新模型列表")) { [weak self] in
                    guard let row = self?.row else { return }; row.onRefresh(row.entry.id)
                }
                refresh.contentTintColor = entry.isProbeEnabled ? NSColor(red: 0.28, green: 0.48, blue: 0.82, alpha: 1) : .tertiaryLabelColor
                let sync = add(.sync, label: "选择同步目标", symbol: entry.targets.contains("dsh") ? "checkmark.circle.fill" : "arrow.down.circle", enabled: !row.busy) { [weak self] in self?.buttons[.sync]?.showMenu() }
                sync.contentTintColor = Self.orange
                sync.makeMenu = { [weak self] in self?.syncMenu() ?? NSMenu() }
            }
            if entry.isDSHOnly {
                add(.sync, label: "重新同步 DSH", symbol: "arrow.down.circle", enabled: !row.busy) { [weak self] in
                    guard let row = self?.row else { return }; row.onSyncTarget(row.entry.id, "dsh")
                }
            }
            if let launch {
                let button = add(.launch, label: "打开 \(launch.cmd)", symbol: launch.icon, enabled: !row.busy,
                                 help: entry.targets.contains("cpa") && !entry.targets.contains(where: { $0.hasPrefix("ccswitch") }) ? "写入 cc-switch 并打开 \(launch.cmd)" : "打开 \(launch.cmd)") { [weak self] in
                    guard let row = self?.row, let launch = Self.launch(for: row.entry) else { return }; row.onLaunchApp(row.entry.id, launch.cmd)
                }
                button.contentTintColor = launch.color
            }
            add(.edit, label: "编辑模型 / 名称", symbol: "pencil", enabled: !row.busy) { [weak self] in self?.row?.onEdit() }
            let delete = add(.delete, label: "删除", symbol: "trash", enabled: !row.busy) { [weak self] in self?.requestDelete?() }
            delete.contentTintColor = Self.red
            if entry.ccMissing == true {
                let reimport = add(.reimport, label: "重新导入 cc-switch", symbol: "arrow.uturn.backward.circle", enabled: !row.busy,
                                  help: "重新导入 cc-switch(provider 缺失但 key 可用)") { [weak self] in self?.row?.onReimport() }
                reimport.contentTintColor = Self.orange
            }
        }
        while modelRows.count > entry.configuredModels.count { modelRows.removeLast().removeFromSuperview() }
        while modelRows.count < entry.configuredModels.count {
            let view = ProviderModelRowView(frame: .zero); addSubview(view); modelRows.append(view)
        }
        for (view, model) in zip(modelRows, entry.configuredModels) {
            view.configure(entry: entry, model: model, app: launch?.cmd, onCopy: row.onCopy)
        }
        if let controller = tagPopover?.contentViewController as? NSHostingController<ProviderTagsEditor> {
            controller.rootView = tagsEditor()
        }
        measuredWidth = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    @discardableResult
    private func button(_ action: ProviderRowAction, label: String, symbol: String?, enabled: Bool,
                        perform: @escaping () -> Void) -> ProviderActionButton {
        let button = buttons[action] ?? ProviderActionButton()
        if buttons[action] == nil { buttons[action] = button; addSubview(button) }
        button.isHidden = false
        button.title = ""
        button.imagePosition = .imageOnly
        button.image = symbol.flatMap { Self.symbol($0, size: action == .copyMenu ? 7 : 12) }
        button.contentTintColor = .secondaryLabelColor
        button.isEnabled = enabled
        button.perform = perform
        button.makeMenu = nil
        button.opensMenuOnHold = false
        button.setAccessibilityLabel(label)
        button.toolTip = label
        button.setRunning(false)
        return button
    }

    @discardableResult
    private func add(_ action: ProviderRowAction, label: String, symbol: String, enabled: Bool,
                     running: Bool = false, help: String? = nil, perform: @escaping () -> Void) -> ProviderActionButton {
        let control = button(action, label: label, symbol: symbol, enabled: enabled, perform: perform)
        control.toolTip = help ?? label
        control.setRunning(running)
        toolbarActions.append(action)
        return control
    }

    private var toolbarWidth: CGFloat {
        guard !toolbarActions.isEmpty else { return 20 }
        return toolbarActions.reduce(CGFloat(0)) { $0 + ($1 == .copyMenu ? 10 : 18) + 7 } - 7
    }

    private func contentWidth(_ width: CGFloat) -> CGFloat { max(60, width - 85 - 8 - toolbarWidth - 8) }

    private func labelHeight(_ label: NSTextField, width: CGFloat) -> CGFloat {
        guard !label.isHidden else { return 0 }
        let height = label.attributedStringValue.boundingRect(with: NSSize(width: width, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return max(14, ceil(height))
    }

    func height(for width: CGFloat) -> CGFloat {
        if measuredWidth == width { return measuredHeight }
        let width = contentWidth(width)
        var height: CGFloat = 18
        for label in [availability, disabledNote, credentials, modelListStatus, modelStatus] where !label.isHidden {
            height += 3 + labelHeight(label, width: width)
        }
        height += 3 + 17 // metadata + tag button
        if !modelRows.isEmpty { height += 4 + CGFloat(modelRows.count) * 20 - 4 }
        measuredWidth = width + 85 + 8 + toolbarWidth + 8
        measuredHeight = height + 14
        return measuredHeight
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height(for: bounds.width > 0 ? bounds.width : 800)) }

    override func layout() {
        super.layout()
        let width = contentWidth(bounds.width)
        buttons[.copyID]?.frame = NSRect(x: 8, y: 7, width: 54, height: 16)
        summary.frame = NSRect(x: 85, y: 7, width: width, height: 18)
        var y: CGFloat = 25
        if !availability.isHidden {
            let h = labelHeight(availability, width: width)
            availability.frame = NSRect(x: 85, y: y + 3, width: width, height: h)
            y += 3 + h
        }
        let metadataY = y + 3
        var tagWidth: CGFloat = 0
        for tag in tags { tagWidth += min(110, ceil(tag.label.intrinsicContentSize.width) + 10) + 4 }
        let availableTags = max(0, width - 20)
        tagWidth = min(tagWidth, availableTags)
        let metadataWidth = max(0, width - tagWidth - 22)
        metadata.frame = NSRect(x: 85, y: metadataY + 2, width: metadataWidth, height: 14)
        var x = 85 + metadataWidth + 4
        for tag in tags {
            let w = min(min(110, ceil(tag.label.intrinsicContentSize.width) + 10), max(0, 85 + width - 18 - x))
            tag.frame = NSRect(x: x, y: metadataY, width: w, height: 17)
            x += w + 4
        }
        buttons[.tags]?.frame = NSRect(x: 85 + width - 16, y: metadataY, width: 16, height: 17)
        y += 20
        for label in [disabledNote, credentials, modelListStatus, modelStatus] where !label.isHidden {
            let h = labelHeight(label, width: width)
            label.frame = NSRect(x: 85, y: y + 3, width: width, height: h)
            y += 3 + h
        }
        for model in modelRows { model.frame = NSRect(x: 85, y: y + 4, width: width, height: 16); y += 20 }
        x = bounds.width - 8 - toolbarWidth
        for action in toolbarActions {
            let w: CGFloat = action == .copyMenu ? 10 : 18
            buttons[action]?.frame = NSRect(x: x, y: 7, width: w, height: 18)
            x += w + 7
        }
        deletedLabel.frame = NSRect(x: bounds.width - 28, y: 7, width: 20, height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = row?.highlighted == true
        if highlighted || hovered {
            (highlighted ? NSColor.controlAccentColor.withAlphaComponent(0.10) : NSColor.labelColor.withAlphaComponent(0.04)).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        if highlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.5).setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).stroke()
        }
        dotColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: 70, y: 11, width: 7, height: 7)).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area); tracking = area
        }
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { closeTransientUI() } }

    func saveTags(_ tags: [String]) {
        guard let row, !row.busy else { return }
        row.onSetTags(row.entry.id, tags)
    }
    private func tagsEditor() -> ProviderTagsEditor {
        ProviderTagsEditor(tags: row?.entry.tags ?? []) { [weak self] tags in self?.saveTags(tags) }
    }
    private func showTags() {
        guard let button = buttons[.tags], button.isEnabled else { return }
        if tagPopover?.isShown == true { tagPopover?.performClose(nil); return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: tagsEditor())
        tagPopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxX)
    }
    func closeTransientUI() { tagPopover?.performClose(nil); tagPopover = nil }

    func copyMenu() -> NSMenu {
        let menu = NSMenu()
        guard let row else { return menu }
        menu.addItem(ProviderMenuItem("复制 BaseURL") { row.onCopy(row.entry.url ?? "") })
        menu.addItem(ProviderMenuItem("复制 API Key") { row.onCopy(Core.shared.extractKey(row.entry) ?? "") })
        if !row.entry.configuredModels.isEmpty {
            let item = NSMenuItem(title: "复制模型名", action: nil, keyEquivalent: "")
            let models = NSMenu()
            for model in row.entry.configuredModels {
                let name = CCSwitchWriter.copyModelName(for: row.entry, model: model)
                models.addItem(ProviderMenuItem(name) { row.onCopy(name) })
            }
            item.submenu = models
            menu.addItem(item)
        }
        return menu
    }

    func syncMenu() -> NSMenu {
        let menu = NSMenu()
        guard let row else { return menu }
        let header = NSMenuItem(title: "同步到…", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (target, title, symbol) in [("ccswitch", "cc-switch(编码 Agent)", "star.fill"), ("cpa", "CPA(本地聚合池)", "shippingbox.fill"),
                                       ("dsh", row.entry.targets.contains("dsh") ? "DSH(重新同步)" : "DSH(DeepSeek Harness)", "arrow.down.circle"),
                                       ("grok", "Grok Build", "sparkles"), ("magpie", row.entry.targets.contains("magpie") ? "Magpie(重新同步)" : "Magpie", "server.rack")] {
            menu.addItem(ProviderMenuItem(title, symbol: symbol) { row.onSyncTarget(row.entry.id, target) })
        }
        return menu
    }

    private static func launch(for entry: HistoryEntry) -> (cmd: String, icon: String, color: NSColor)? {
        if entry.targets.contains("grok") { return ("grok", "sparkles", NSColor(red: 0.35, green: 0.45, blue: 0.85, alpha: 1)) }
        if entry.targets.contains("ccswitch-opencode") { return ("opencode", "chevron.left.forwardslash.chevron.right", NSColor(red: 0.25, green: 0.48, blue: 0.85, alpha: 1)) }
        if entry.targets.contains("ccswitch-codex") { return ("codex", "c.circle.fill", green) }
        if entry.targets.contains("ccswitch") { return ("claude", "star.fill", NSColor(red: 0.85, green: 0.48, blue: 0.18, alpha: 1)) }
        if entry.targets.contains("cpa") {
            switch Core.routeAppType(selectedModels: entry.models ?? entry.model.map { [$0] } ?? [], modelsOverride: nil, default: "opencode") {
            case "claude": return ("claude", "star.fill", NSColor(red: 0.85, green: 0.48, blue: 0.18, alpha: 1))
            case "codex": return ("codex", "c.circle.fill", green)
            default: return ("opencode", "chevron.left.forwardslash.chevron.right", NSColor(red: 0.25, green: 0.48, blue: 0.85, alpha: 1))
            }
        }
        return nil
    }
}
