import AppKit
import SwiftUI
import KeyDropCore
weak var appDelegateWeak: AppDelegate?
enum AppDelegateRef { static var shared: AppDelegate? { appDelegateWeak } }
let home = NSTemporaryDirectory() + "KeyDropScrollBenchmark-" + UUID().uuidString
try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: home) }
for (key, value) in ["KEYDROP_HOME":home, "KEYDROP_CC_DB":home+"/absent.db", "KEYDROP_CPA_CONFIG":home+"/absent.yaml", "KEYDROP_NO_AUTOPROXY":"1", "KEYDROP_LLM_PARSE":"0"] { setenv(key, value, 1) }
NSApplication.shared.setActivationPolicy(.prohibited)
let count = 134
let entries: [HistoryEntry] = (0..<count).map { i in
    let models = (0..<(i == 10 ? 26 : 2)).map { "model-\(i)-\($0)" }
    let keys = (0..<(i.isMultiple(of: 30) ? 16 : 1)).map { "sk-perf-\(i)-\($0)-abcdefghijklmnopqrstuvwxyz0123456789" }
    var e = HistoryEntry(id: "fixture-\(i)", ts: 1_790_000_000 + Double(i), raw: "https://example.invalid/v1\n" + keys.joined(separator: "\n"), format: keys.count > 1 ? "cpa-multikey" : "test", name: "Provider \(i)", url: "https://example.invalid/v1", model: models.first, models: models, key: keys.count == 1 ? keys[0] : nil, keyMasked: "fixture", targets: ["cpa"], ccProviderID: nil, ccRenamedFrom: nil, ccRenamedTo: nil, cpaConfigPath: nil, status: "active", health: "ok", healthAt: 1_790_000_000)
    let point = ProbePoint(t: 1_790_000_000, ms: 150, ok: true, cpa: true)
    e.modelProbeLog = Dictionary(uniqueKeysWithValues: models.map { ($0, Array(repeating: point, count: 14)) })
    return e
}
struct Fixture: View {
    let entries: [HistoryEntry]
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(entries, id: \.id) { e in
                    HistoryRow(entry: e, refreshing: false, busy: false, onDelete: {}, onVerify: {_ in}, onCopy: {_ in}, onCopyId: {_ in}, onRefresh: {_ in}, onSyncTarget: {_,_ in}, onLaunchApp: {_,_ in}, onCopyCurl: {}, onReimport: {}, onEdit: {}, highlighted: false)
                }
            }
        }
    }
}
MainActor.assumeIsolated {
    let begin = DispatchTime.now().uptimeNanoseconds
    let host = NSHostingView(rootView: Fixture(entries: entries).environment(\.colorScheme, .light))
    host.frame = NSRect(x: 0, y: 0, width: 840, height: 650)
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    func pump() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002)); host.layoutSubtreeIfNeeded(); host.displayIfNeeded() }
    for _ in 0..<3 { pump() }
    print(String(format: "Initial layout: %.2f ms", Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000))
    func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
    guard let scroll = scrollViews(host).first, let document = scroll.documentView else { fatalError("No scroll view") }
    var samples: [Double] = []
    for i in 0..<90 {
        let start = DispatchTime.now().uptimeNanoseconds
        let extent = max(0, document.bounds.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: extent * CGFloat(i % 45) / 44))
        scroll.reflectScrolledClipView(scroll.contentView)
        pump()
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
    samples.sort()
    print(String(format: "Scroll steps: median %.2f ms, p95 %.2f ms, max %.2f ms, over 16.7ms: %d/%d", samples[45], samples[85], samples.last!, samples.filter { $0 > 16.7 }.count, samples.count))
    // 修复前同一夹具 median 333ms / p95 508ms；此预算防止主要收益回退，不能作为屏幕帧率指标。
    if CommandLine.arguments.contains("--check") {
        precondition(samples[45] < 250 && samples[85] < 400,
                     "离屏滚动 CPU 耗时超出预算（median <250ms, p95 <400ms）")
    }
    if let pathIndex = CommandLine.arguments.firstIndex(of: "--image"), pathIndex + 1 < CommandLine.arguments.count,
       let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[pathIndex + 1]))
    }
    _ = window
}
