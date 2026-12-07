import AppKit
import SwiftUI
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
    let scrolls = scrollViews(host)
    if let scroll = scrolls.max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }) {
        check(scroll.contentView.bounds.minY < 10, "新导入记录定位到列表顶部")
    } else { check(false, "找到 Provider 滚动区域") }
    capture("panel-import-revealed")
    // 重复定位旧 Provider，检查 LazyVStack 中尚未显示的非首行。
    state.revealHistoryEntry(entries[18].id); pump(0.4)
    if let scroll = scrollViews(host).max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }) {
        check(scroll.contentView.bounds.minY > 100, "重复导入可定位下方已有记录")
    }
    capture("panel-existing-revealed")
    state.revealHistoryEntry(entries[0].id); pump(0.4)
    if let scroll = scrollViews(host).max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }) {
        check(scroll.contentView.bounds.minY < 10, "定位旧记录后再次导入可返回顶部")
    }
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
    window.orderOut(nil)
}
print("Panel 布局回归: \(failures) 失败；截图: \(output)")
exit(failures == 0 ? 0 : 1)
