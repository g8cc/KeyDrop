import AppKit
import SwiftUI
import Vision
import KeyDropCore

weak var appDelegateWeak: AppDelegate?
enum AppDelegateRef { static var shared: AppDelegate? { appDelegateWeak } }

// 整个主面板的离屏布局夹具。隔离配置、凭据和账本，不显示窗口、不启动后台探测。
let fixtureHome = NSTemporaryDirectory() + "KeyDropPanelLayout-" + UUID().uuidString
try FileManager.default.createDirectory(atPath: fixtureHome, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: fixtureHome) }
for (key, value) in ["KEYDROP_HOME": fixtureHome, "KEYDROP_CC_DB": fixtureHome + "/absent.db",
                     "KEYDROP_CPA_CONFIG": fixtureHome + "/absent.yaml", "DSH_HOME": fixtureHome + "/dsh",
                     "KEYDROP_NO_AUTOPROXY": "1", "KEYDROP_LLM_PARSE": "0"] { setenv(key, value, 1) }
NSApplication.shared.setActivationPolicy(.prohibited)
let output = CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory() + "KeyDropPanelLayout"
try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
let now = Date().timeIntervalSince1970
let entries: [HistoryEntry] = (0..<24).map { i in
    let models = ["gpt-fixture-chat", "fixture-reasoner"]
    var e = HistoryEntry(id: "panel-fixture-\(i)", ts: now - Double(i * 60), raw: "", format: "json",
                         name: i == 0 ? "刚导入的 Provider" : "Provider \(i)", url: "https://fixture-\(i).invalid/v1",
                         model: models[0], models: models, key: "sk-fixture-layout-\(i)", keyMasked: "sk-…fixture",
                         targets: [], ccProviderID: nil, ccRenamedFrom: nil, ccRenamedTo: nil, cpaConfigPath: nil,
                         status: "active", health: "ok", healthAt: now)
    e.modelProbeLog = Dictionary(uniqueKeysWithValues: models.map { ($0, [ProbePoint(t: now, ms: 160, ok: true)]) })
    switch i % 6 {
    case 0: e.probeEnabled = false
    case 1: e.modelProbeLog = nil
    case 2: e.modelProbeLog?[models[1]] = [ProbePoint(t: now, ms: nil, ok: false)]
    case 3, 4:
        e.health = i % 6 == 3 ? "dead" : "quota"
        e.modelProbeLog = Dictionary(uniqueKeysWithValues: models.map { ($0, [ProbePoint(t: now, ms: nil, ok: false)]) })
    default: break
    }
    return e
}
for entry in entries { try Core.shared.history.append(entry) }
func scrollViews(_ view: NSView) -> [NSScrollView] {
    (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
}
var failures = 0
func check(_ condition: Bool, _ message: String) {
    print("\(condition ? "✓" : "✗") \(message)")
    if !condition { failures += 1 }
}
MainActor.assumeIsolated {
    let state = AppState()
    state.useCC = true; state.useGrok = true; state.useCPA = true; state.useDSH = true; state.useMagpie = true
    state.importAllowProbes = false
    let host = NSHostingView(rootView: PanelView(state: state, startServicesOnAppear: false).environment(\.colorScheme, .light))
    host.frame = NSRect(x: 0, y: 0, width: 800, height: 720)
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    func pump(_ seconds: Double = 0.15) {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds / 5))
            host.displayIfNeeded()
        }
    }
    func capture(_ name: String) {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("Missing bitmap") }
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: host.bounds.size)
        image.lockFocus()
        NSColor.windowBackgroundColor.setFill(); host.bounds.fill()
        NSImage(cgImage: rep.cgImage!, size: host.bounds.size).draw(in: host.bounds)
        image.unlockFocus()
        let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output + "/" + name + ".png"))
    }
    func rowIsVisible(_ id: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        return renderedTextContains("fixture-\(index).invalid")
    }
    func renderedTextContains(_ fragment: String) -> Bool {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        // 离屏窗口不提供辅助功能树。识别自身已渲染的截图，确认目标行真的画在可见区域。
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { return false }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
            // OCR 会把数字 0 识别成字母 O；夹具主机名的数字部分没有字母，因此统一比较即可。
            func normalized(_ value: String) -> String {
                value.lowercased().replacingOccurrences(of: "0", with: "o")
            }
            let expected = normalized(fragment)
            return (request.results ?? []).contains { observation in
                observation.topCandidates(3).contains { normalized($0.string).contains(expected) }
            }
        } catch {
            print("可见行识别失败: \(error)")
            return false
        }
    }
    for (width, height) in [(600, 520), (800, 720), (1060, 820)] {
        window.setContentSize(NSSize(width: width, height: height)); pump()
        check(abs(host.bounds.width - CGFloat(width)) < 1 && abs(host.bounds.height - CGFloat(height)) < 1,
              "\(width)px 完整面板匹配窗口尺寸")
        check(!window.isVisible, "\(width)px 夹具保持离屏，不影响当前窗口")
        capture("panel-\(width)")
    }
    window.setContentSize(NSSize(width: 800, height: 720)); pump()
    state.historyQuery = "没有匹配的旧搜索"; state.historyFilter = .dead; pump()
    capture("panel-empty-search")
    state.revealHistoryEntry(entries[0].id); pump(0.4)
    check(state.historyQuery.isEmpty && state.historyFilter == .all, "定位清除旧搜索和状态筛选")
    check(rowIsVisible(entries[0].id), "新导入的禁用探测 Provider 定位到所属分组且可见")
    capture("panel-import-revealed")
    // 定位各分组里的实际行，不能用“滚动位置在顶部”代替目标可见性。
    state.revealHistoryEntry(entries[18].id); pump(0.4)
    check(rowIsVisible(entries[18].id), "重复导入可定位分组内已有记录")
    capture("panel-existing-revealed")
    state.revealHistoryEntry(entries[0].id); pump(0.4)
    check(rowIsVisible(entries[0].id), "定位旧记录后再次导入仍能定位到新记录")
    capture("panel-repeated-import-revealed")
    state.revealHistoryEntry(entries[3].id); pump(0.4)
    check(rowIsVisible(entries[3].id), "定位失败记录会自动展开原本折叠的失败分组")
    capture("panel-failed-revealed")
    state.revealHistoryEntry(entries[4].id); pump(0.4)
    check(rowIsVisible(entries[4].id), "定位额度耗尽记录会自动展开所属分组")
    capture("panel-quota-revealed")
    state.historyQuery = entries[3].id; pump(0.4)
    check(rowIsVisible(entries[3].id), "跨组搜索能直接看到失败记录")
    state.historyQuery = ""
    state.historyFilter = .attention; pump(0.4)
    check(rowIsVisible(entries[2].id), "部分通过筛选显示所属记录及独立分组标题")
    capture("panel-partial-filter")
    window.setContentSize(NSSize(width: 600, height: 520)); pump()
    capture("panel-partial-filter-600")
    state.historyFilter = .unverified; pump(0.4)
    check(rowIsVisible(entries[1].id), "待验证筛选保留记录并显示缺少实测证据的说明")
    capture("panel-unverified-filter-600")
    window.setContentSize(NSSize(width: 800, height: 720)); pump()
    state.historyFilter = .dead; pump()
    capture("panel-failed-filter")
    window.setContentSize(NSSize(width: 600, height: 520)); pump()
    capture("panel-failed-filter-600")
    state.historyFilter = .all; state.isBusy = true; state.busyLabel = "解析内容…"
    window.setContentSize(NSSize(width: 600, height: 520)); pump()
    capture("panel-busy-600")
    state.isBusy = false; state.importAllowProbes = true
    window.setContentSize(NSSize(width: 800, height: 720))
    window.appearance = NSAppearance(named: .darkAqua)
    host.rootView = PanelView(state: state, startServicesOnAppear: false).environment(\.colorScheme, .dark)
    pump()
    capture("panel-dark-800")
    // 原生触发器：预创建但不在可见区时不能加载，当前页只触发一次。
    let triggerWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                                 styleMask: .borderless, backing: .buffered, defer: false)
    let triggerScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
    let triggerDocument = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 2000))
    let trigger = HistoryPageLoadView(frame: NSRect(x: 0, y: 1968, width: 240, height: 32))
    triggerDocument.addSubview(trigger)
    triggerScroll.documentView = triggerDocument
    triggerWindow.contentView = triggerScroll
    var triggerCalls = 0
    var triggerPages = HistoryPagination()
    triggerScroll.contentView.scroll(to: .zero)
    trigger.configure(cursor: triggerPages.cursor, loadedCount: 20, totalCount: 60) { triggerCalls += 1 }
    pump()
    check(triggerCalls == 0, "预创建的页尾尚未进入可见区时不自动加载")
    triggerScroll.contentView.scroll(to: NSPoint(x: 0, y: 1880)); pump()
    check(triggerCalls == 1, "页尾进入当前列表可见区后触发下一批")
    triggerScroll.reflectScrolledClipView(triggerScroll.contentView); pump()
    check(triggerCalls == 1, "同一页尾重复通知不重复加载")
    triggerDocument.setFrameSize(NSSize(width: 240, height: 4000))
    trigger.setFrameOrigin(NSPoint(x: 0, y: 3968))
    triggerPages.loadNextPage(after: triggerPages.cursor, totalCount: 60)
    trigger.configure(cursor: triggerPages.cursor, loadedCount: 40, totalCount: 60) { triggerCalls += 1 }
    pump()
    check(triggerCalls == 1, "追加后新页尾离开可见区，不会一口气加载全部")
    triggerScroll.contentView.scroll(to: NSPoint(x: 0, y: 3880)); pump()
    check(triggerCalls == 2, "下一次触底继续加载后续分页")
    trigger.stopObserving()
    triggerWindow.orderOut(nil)

    // 单独验证 61 条结果的完整分页，避免仅首屏截图掩盖后续记录未加载。
    for i in 0..<61 {
        var entry = entries[5]
        entry.id = String(format: "pagination-fixture-%04d", i)
        entry.name = "分页专用 Provider \(i)"
        entry.url = "https://pagination-\(i).invalid/v1"
        entry.ts = now + Double(61 - i)
        if i == 60 {
            let models = (0..<26).map { "pagination-model-\($0)" }
            entry.model = models.first
            entry.models = models
            entry.modelProbeLog = Dictionary(uniqueKeysWithValues: models.map {
                ($0, [ProbePoint(t: now, ms: 160, ok: true)])
            })
        }
        try! Core.shared.history.append(entry)
    }
    state.historyVersion += 1
    state.historyQuery = "pagination-fixture"; pump(0.4)
    func pageLoadViews(_ view: NSView) -> [HistoryPageLoadView] {
        (view as? HistoryPageLoadView).map { [$0] } ?? view.subviews.flatMap(pageLoadViews)
    }
    let list = scrollViews(host).max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }!
    func loadedCount() -> Int { pageLoadViews(host).map(\.loadedCount).max() ?? 0 }
    // 懒布局可能尚未创建页尾；先滚到首批末端，原生可见性触发器应只追加一批。
    let firstHeight = list.documentView!.bounds.height
    check(firstHeight < 5000, "61 条结果首次仅提交首批行，不一次性撑开整表")
    var observedPages: [Int] = []
    for _ in 0..<24 {
        let extent = max(0, list.documentView!.bounds.height - list.contentView.bounds.height)
        list.contentView.scroll(to: NSPoint(x: 0, y: extent))
        list.reflectScrolledClipView(list.contentView)
        pump(0.2)
        let count = loadedCount()
        if count > 0 && observedPages.last != count { observedPages.append(count) }
        if count == 61 { break }
    }
    check(loadedCount() == 61, "连续触底能自动加载到第 61 条，不停在第二页")
    check(observedPages.allSatisfy { [20, 40, 60, 61].contains($0) }, "自动加载遵守 20 条批次及末页边界")
    pump(0.4)
    check(loadedCount() == 61, "末页重复可见不再重复追加")
    state.historyQuery = "pagination-fixture-0060"; pump(0.4)
    check(renderedTextContains("pagination-60.invalid"), "未在首批的记录可直接从完整历史中搜索")
    state.historyQuery = "pagination-fixture"; pump(0.4)
    check(list.documentView!.bounds.height < 5000, "更换查询后分页重置为首批")
    state.revealHistoryEntry("pagination-fixture-0060"); pump(0.6)
    check(renderedTextContains("pagination-60.invalid"), "重复导入直接定位末页 26 模型长行，名称不会被裁掉")
    capture("panel-pagination-revealed")
    state.revealHistoryEntry("pagination-fixture-0000"); pump(0.6)
    check(renderedTextContains("pagination-0.invalid"), "浏览末页后再次导入能准确返回首批记录")
    capture("panel-pagination-returned")
    check(!window.isVisible, "分页验收始终保持离屏，不影响当前窗口")
    window.orderOut(nil)

    let helpHost = NSHostingView(rootView: ProviderClassificationHelp().environment(\.colorScheme, .light))
    let helpSize = helpHost.fittingSize
    check(helpSize.width <= 360 && helpSize.height > 0 && helpSize.height <= 600,
          "分类说明在 360pt 弹窗内完整排版且高度不超过 600pt")
    helpHost.frame = NSRect(origin: .zero, size: helpSize)
    let helpWindow = NSWindow(contentRect: helpHost.frame, styleMask: .borderless, backing: .buffered, defer: false)
    helpWindow.contentView = helpHost
    helpHost.layoutSubtreeIfNeeded()
    if let bitmap = helpHost.bitmapImageRepForCachingDisplay(in: helpHost.bounds) {
        helpHost.cacheDisplay(in: helpHost.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output + "/provider-classification-help.png"))
    }
    check(!helpWindow.isVisible, "分类说明验收保持离屏，不启动探测或弹出用户窗口")
    helpWindow.orderOut(nil)
}
print("Panel 布局回归: \(failures) 失败；截图: \(output)")
exit(failures == 0 ? 0 : 1)
