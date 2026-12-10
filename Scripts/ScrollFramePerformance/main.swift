import AppKit
import QuartzCore
import SwiftUI
import KeyDropCore
import os

weak var appDelegateWeak: AppDelegate?
enum AppDelegateRef { static var shared: AppDelegate? { appDelegateWeak } }

// 只观察独立测试进程。先检查显示环境，锁屏/休眠时不创建窗口，也不把空回调计为通过。
let args = CommandLine.arguments
func argument(_ name: String, default fallback: String) -> String {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return fallback }
    return args[i + 1]
}
if args.contains("--self-test") { exit(runMetricSelfTests() == 0 ? 0 : 1) }
let output = argument("--output", default: NSTemporaryDirectory() + "keydrop-visible-scroll-" + UUID().uuidString)
let runID = UUID().uuidString
let providerCount = Int(argument("--providers", default: "134")) ?? 134
let seconds = Double(argument("--seconds", default: "15")) ?? 15
let signpostsEnabled = args.contains("--signposts")
precondition((1...1000).contains(providerCount) && (2...30).contains(seconds))
try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
setbuf(stdout, nil)

extension DisplayReadiness {
    static func current() -> DisplayReadiness {
        let display = CGMainDisplayID()
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return DisplayReadiness(online: CGDisplayIsOnline(display) != 0,
                                active: CGDisplayIsActive(display) != 0,
                                asleep: CGDisplayIsAsleep(display) != 0,
                                screenLocked: session?["CGSSessionScreenIsLocked"] as? Bool ?? false,
                                sessionOnConsole: session?[kCGSessionOnConsoleKey as String] as? Bool ?? false)
    }
}
// 明确覆盖本轮状态，避免复用输出目录后把上一次成功报告当成本次结果。
for name in ["phase", "frames.json", "visible-panel.png"] {
    let path = output + "/" + name
    if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
}
let displayReadiness = DisplayReadiness.current()
let initialReport: [String: Any] = ["runID": runID, "measurementValid": false, "passed": false,
                                  "status": displayReadiness.ready ? (args.contains("--preflight") ? "preflight-only" : "running") : "blocked",
                                  "servicesStarted": false, "liveProviderProbes": false]
try JSONSerialization.data(withJSONObject: initialReport, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: output + "/report.json"), options: .atomic)
let readinessEncoder = JSONEncoder(); readinessEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try readinessEncoder.encode(displayReadiness).write(to: URL(fileURLWithPath: output + "/display-preflight.json"))
guard displayReadiness.ready else {
    print("BLOCKED: 显示器或登录会话不具备可见采样条件（active=\(displayReadiness.active), asleep=\(displayReadiness.asleep), locked=\(displayReadiness.screenLocked), onConsole=\(displayReadiness.sessionOnConsole)）。解锁并保持屏幕点亮后重试；未创建测试窗口，未采样其他进程。")
    exit(2)
}
if args.contains("--preflight") { print("显示环境检查通过，尚未创建测试窗口。"); exit(0) }
let fixtureSetupStart = CACurrentMediaTime()
let fixtureHome = NSTemporaryDirectory() + "KeyDropVisibleScroll-" + UUID().uuidString
try FileManager.default.createDirectory(atPath: fixtureHome, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: fixtureHome) }
for (key, value) in [
    "KEYDROP_HOME": fixtureHome, "KEYDROP_CC_DB": fixtureHome + "/absent.db",
    "KEYDROP_CPA_CONFIG": fixtureHome + "/absent.yaml", "KEYDROP_CLASH_PROFILES": fixtureHome + "/clash",
    "KEYDROP_GROK_CONFIG": fixtureHome + "/grok.toml", "DSH_HOME": fixtureHome + "/dsh",
    "KEYDROP_DSH_SETTINGS": fixtureHome + "/dsh/settings.yaml",
    "KEYDROP_DSH_CREDENTIALS": fixtureHome + "/dsh/credentials.yaml",
    "KEYDROP_NO_AUTOPROXY": "1", "KEYDROP_LLM_PARSE": "0"
] { setenv(key, value, 1) }
let now = Date().timeIntervalSince1970
let entries = (0..<providerCount).map { i -> HistoryEntry in
    let models = (0..<(i == 10 ? 26 : 2)).map { "model-\(i)-\($0)" }
    let keys = (0..<(i.isMultiple(of: 30) ? 16 : 1)).map { "sk-fixture-\(i)-\($0)-abcdefghijklmnopqrstuvwxyz0123456789" }
    var e = HistoryEntry(id: String(format: "visible-fixture-%04d", i), ts: now - Double(i),
                         raw: "https://fixture-\(i).invalid/v1\n" + keys.joined(separator: "\n"),
                         format: keys.count > 1 ? "cpa-multikey" : "test", name: "模拟 Provider \(i)",
                         url: "https://fixture-\(i).invalid/v1", model: models.first, models: models,
                         key: keys.count == 1 ? keys[0] : nil, keyMasked: "fixture",
                         targets: ["cpa"], ccProviderID: nil, ccRenamedFrom: nil, ccRenamedTo: nil,
                         cpaConfigPath: nil, status: "active", health: "ok", healthAt: now)
    let point = ProbePoint(t: now, ms: 150, ok: true, cpa: true)
    e.modelProbeLog = Dictionary(uniqueKeysWithValues: models.map { ($0, Array(repeating: point, count: 14)) })
    return e
}
let fixtureSetupMS = (CACurrentMediaTime() - fixtureSetupStart) * 1000
var initialLayoutMS: Double = 0
print(String(format: "Fixture setup: %.2fms", fixtureSetupMS))

final class NonactivatingBenchmarkPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class ScrollSampler: NSObject {
    let panel: NSPanel
    let host: NSView
    let scroll: NSScrollView
    let initialFrontmostPID: Int32?
    let expectedFPS: Int
    var displayLink: CADisplayLink?
    var samples: [FrameSample] = []
    var phaseIndex = -1
    let phases = ["idle", "wheel", "load-through", "thumb-first", "thumb-repeat"]
    var paginationCoverage = PaginationCoverage()
    weak var paginationView: HistoryPageLoadView?
    var lastPaginationObservation: Double = 0
    var loadedAtPhaseStart: [String: Int] = [:]
    var phaseStart = CACurrentMediaTime()
    var previousCallback: Double?
    var previousDisplay: Double?
    var start = CACurrentMediaTime()
    var failed = false
    var measurementValid = false
    var startupTimer: Timer?
    var readinessTimer: Timer?
    let signposter = OSSignposter(subsystem: "com.keydrop.scrollbenchmark", category: "VisibleScroll")
    let signpostsEnabled: Bool
    var phaseSignpost: OSSignpostIntervalState?

    init(panel: NSPanel, host: NSView, scroll: NSScrollView, initialFrontmostPID: Int32?, signpostsEnabled: Bool) {
        self.panel = panel; self.host = host; self.scroll = scroll
        self.initialFrontmostPID = initialFrontmostPID
        self.signpostsEnabled = signpostsEnabled
        expectedFPS = max(1, panel.screen?.maximumFramesPerSecond ?? 60)
        super.init()
    }

    func begin() {
        let link = panel.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(expectedFPS), maximum: Float(expectedFPS), preferred: Float(expectedFPS))
        displayLink = link
        start = CACurrentMediaTime(); phaseStart = start
        link.add(to: .main, forMode: .common)
        startupTimer = Timer.scheduledTimer(withTimeInterval: seconds * 5 + 60, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(error: "显示回调超时，不能把未发生的滚动视为通过") }
        }
        readinessTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if !DisplayReadiness.current().ready { self?.finish(error: "采样中途显示环境失效") }
            }
        }
        print("Visible scroll pid=\(ProcessInfo.processInfo.processIdentifier), providers=\(providerCount), target=\(expectedFPS)Hz")
    }

    @objc func tick(_ link: CADisplayLink) {
        let time = CACurrentMediaTime()
        if phaseIndex < 0 {
            guard time - start >= 1.5 else { return }
            advance(at: time)
            return
        }
        let duration = phaseIndex == 0 ? 2.0 : seconds
        if time - phaseStart >= duration {
            advance(at: time)
            return
        }
        let phase = phases[phaseIndex]
        if time - lastPaginationObservation >= 0.2 {
            observePagination()
            lastPaginationObservation = time
        }
        let interval = previousCallback.map { (time - $0) * 1000 }
        let displayInterval = previousDisplay.map { (link.timestamp - $0) * 1000 }
        previousCallback = time; previousDisplay = link.timestamp
        let scrollSignpost = signpostsEnabled
            ? signposter.beginInterval("ScrollMutation", id: .exclusive, "phase=\(phase, privacy: .public)") : nil
        let workStart = CACurrentMediaTime()
        let extent = max(0, (scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.height)
        let elapsed = time - phaseStart
        let desiredY: CGFloat
        if phase == "idle" { desiredY = 0 }
        else if phase == "wheel" {
            desiredY = min(extent, CGFloat(elapsed * 1200))
        } else if phase == "load-through" {
            // 连续到达当前页尾，直到所有分页已加载；小幅往返保留实际滚动样本。
            desiredY = extent * (Int(elapsed / 0.15).isMultiple(of: 2) ? 1 : 0.98)
        } else {
            desiredY = extent * CGFloat(thumbSweepFraction(elapsed: elapsed, duration: seconds))
        }
        if phase == "wheel" {
            let delta = Int32((scroll.contentView.bounds.minY - desiredY).rounded())
            if let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                     wheel1: delta, wheel2: 0, wheel3: 0),
               let event = NSEvent(cgEvent: cgEvent) {
                // 只把事件交给本进程的测试列表，绝不全局发送鼠标/键盘事件。
                scroll.scrollWheel(with: event)
            }
        } else {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: desiredY))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        let workMS = (CACurrentMediaTime() - workStart) * 1000
        if let scrollSignpost { signposter.endInterval("ScrollMutation", scrollSignpost) }
        if let interval, let displayInterval {
            samples.append(FrameSample(phase: phase, time: time - start, intervalMS: interval,
                                       displayIntervalMS: displayInterval, scrollWorkMS: workMS,
                                       y: Double(scroll.contentView.bounds.minY),
                                       extent: Double(max(0, (scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.height)),
                                       documentHeight: Double(scroll.documentView?.bounds.height ?? 0),
                                       viewportHeight: Double(scroll.contentView.bounds.height),
                                       visible: panel.isVisible && panel.occlusionState.contains(.visible),
                                       active: NSApp.isActive || panel.isKeyWindow || panel.isMainWindow))
        }
    }

    func advance(at time: Double) {
        if phaseIndex >= 0 {
            printSummary(phases[phaseIndex])
            if let phaseSignpost { signposter.endInterval("BenchmarkPhase", phaseSignpost); self.phaseSignpost = nil }
        }
        phaseIndex += 1
        guard phaseIndex < phases.count else { finish(); return }
        guard DisplayReadiness.current().ready else { finish(error: "采样中途显示环境失效"); return }
        let phase = phases[phaseIndex]
        if signpostsEnabled { phaseSignpost = signposter.beginInterval("BenchmarkPhase", id: .exclusive, "phase=\(phase, privacy: .public)") }
        phaseStart = CACurrentMediaTime(); previousCallback = nil; previousDisplay = nil
        scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
        observePagination()
        loadedAtPhaseStart[phases[phaseIndex]] = paginationCoverage.maximumLoadedCount
        print("phase=\(phases[phaseIndex]), loaded=\(paginationCoverage.maximumLoadedCount)")
        try? phases[phaseIndex].write(toFile: output + "/phase", atomically: true, encoding: .utf8)
    }

    func observePagination() {
        if paginationView?.window == nil {
            func find(_ view: NSView) -> HistoryPageLoadView? {
                if let view = view as? HistoryPageLoadView { return view }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            paginationView = find(scroll)
        }
        if let view = paginationView {
            paginationCoverage.observe(loaded: view.loadedCount, total: view.totalCount)
        }
    }

    func printSummary(_ phase: String) {
        let frames = samples.filter { $0.phase == phase }
        let values = timingStats(frames.map(\.intervalMS))
        print(String(format: "%@: %d callbacks, median %.2fms, p95 %.2fms, p99 %.2fms, max %.2fms, >100ms %d",
                     phase, frames.count, values["median"] ?? 0, values["p95"] ?? 0,
                     values["p99"] ?? 0, values["max"] ?? 0, frames.filter { $0.intervalMS > 100 }.count))
    }

    func capture() {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: output + "/visible-panel.png"))
        }
    }

    func finish(error: String? = nil) {
        guard displayLink != nil else { return }
        displayLink?.invalidate(); displayLink = nil; startupTimer?.invalidate(); readinessTimer?.invalidate()
        if let phaseSignpost { signposter.endInterval("BenchmarkPhase", phaseSignpost); self.phaseSignpost = nil }
        if let error { print("ERROR: \(error)"); failed = true }
        let frameBudget = 1000.0 / Double(expectedFPS)
        let phaseReports = phases.map { phase in
            evaluatePhase(phase, samples: samples, frameBudgetMS: frameBudget,
                          duration: phase == "idle" ? 2 : seconds)
        }
        let focusPreserved = initialFrontmostPID != nil
            && initialFrontmostPID == NSWorkspace.shared.frontmostApplication?.processIdentifier
        observePagination()
        let paginationComplete = paginationCoverage.complete(expected: providerCount)
        if !paginationComplete { print("INVALID: 未加载全部分页（\(paginationCoverage.maximumLoadedCount)/\(providerCount)）") }
        measurementValid = error == nil && focusPreserved && DisplayReadiness.current().ready
            && phaseReports.allSatisfy(\.measurementValid) && paginationComplete
        failed = !measurementValid || !phaseReports.allSatisfy(\.withinBudget)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(samples).write(to: URL(fileURLWithPath: output + "/frames.json"))
        var report: [String: Any] = ["runID": runID, "providers": providerCount, "targetCallbackHz": expectedFPS,
                                   "status": measurementValid ? (failed ? "performance-failed" : "passed") : "invalid",
                                   "frameBudgetMS": frameBudget, "fixtureSetupMS": fixtureSetupMS,
                                   "fixtureSource": "in-memory synthetic HistoryEntry array; no history ledger append",
                                   "signpostsEnabled": signpostsEnabled,
                                   "initialLayoutMS": initialLayoutMS,
                                   "maximumLoadedProviders": paginationCoverage.maximumLoadedCount,
                                   "paginationComplete": paginationComplete,
                                   "loadedAtPhaseStart": loadedAtPhaseStart,
                                   "phases": (try? JSONSerialization.jsonObject(with: encoder.encode(phaseReports))) ?? [],
                                   "measurementValid": measurementValid,
                                   "passed": !failed, "pid": ProcessInfo.processInfo.processIdentifier,
                                   "frontmostPreserved": focusPreserved,
                                   "measurement": "Visible-window display-link callback pacing; not GPU-presented FPS",
                                   "servicesStarted": false, "liveProviderProbes": false]
        if let error { report["error"] = error }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: output + "/report.json"))
        }
        capture()
        panel.orderOut(nil); panel.close()
        print("Visible scroll benchmark: \(failed ? "FAIL" : "PASS"), report: \(output)/report.json")
        NSApp.stop(nil)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(event, atStart: false) }
    }
}

func scrollViews(_ view: NSView) -> [NSScrollView] {
    (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
}
var resultFailed = true
var resultValid = false
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let initialFrontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    app.setActivationPolicy(.accessory)
    let state = AppState()
    state.useCC = true; state.useGrok = true; state.useCPA = true; state.useDSH = true; state.useMagpie = true
    let layoutStart = CACurrentMediaTime()
    let host = NSHostingView(rootView: PanelView(state: state, fixtureHistoryEntries: entries, startServicesOnAppear: false).environment(\.colorScheme, .light))
    let screen = NSScreen.main!
    let size = NSSize(width: 840, height: min(740, screen.visibleFrame.height - 40))
    let rect = NSRect(x: screen.visibleFrame.maxX - size.width - 20, y: screen.visibleFrame.minY + 20,
                      width: size.width, height: size.height)
    let panel = NonactivatingBenchmarkPanel(contentRect: rect, styleMask: [.titled, .nonactivatingPanel],
                                          backing: .buffered, defer: false)
    panel.title = "KeyDrop 滚动验收 · 隔离模拟数据 · 自动关闭"
    panel.contentView = host; panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false; panel.ignoresMouseEvents = true
    panel.level = .floating
    panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    panel.orderFrontRegardless()
    host.layoutSubtreeIfNeeded()
    initialLayoutMS = (CACurrentMediaTime() - layoutStart) * 1000
    print(String(format: "Initial window layout: %.2fms", initialLayoutMS))
    guard let scroll = scrollViews(host).max(by: {
        ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
    }), scroll.documentView != nil else { fatalError("Missing provider scroll view") }
    let sampler = ScrollSampler(panel: panel, host: host, scroll: scroll, initialFrontmostPID: initialFrontmostPID, signpostsEnabled: signpostsEnabled)
    app.finishLaunching()
    DispatchQueue.main.async { sampler.begin() }
    app.run()
    resultFailed = sampler.failed
    resultValid = sampler.measurementValid
}
if !resultValid { exit(2) }
if args.contains("--check") && resultFailed { exit(1) }
