import Foundation

struct DisplayReadiness: Codable {
    let online: Bool
    let active: Bool
    let asleep: Bool
    let screenLocked: Bool
    let sessionOnConsole: Bool
    var ready: Bool { online && active && !asleep && !screenLocked && sessionOnConsole }
}

struct FrameSample: Codable {
    let phase: String
    let time: Double
    let intervalMS: Double
    let displayIntervalMS: Double
    let scrollWorkMS: Double
    let y: Double
    let extent: Double
    let documentHeight: Double
    let viewportHeight: Double
    let visible: Bool
    let active: Bool
}

// 必须覆盖所有分页，不能把只渲染首批的结果当成完整列表验收。
struct PaginationCoverage {
    private(set) var maximumLoadedCount = 0
    private(set) var reportedTotalCount = 0
    private var invalid = false

    mutating func observe(loaded: Int, total: Int) {
        guard loaded >= 0, total >= loaded else { invalid = true; return }
        maximumLoadedCount = max(maximumLoadedCount, loaded)
        reportedTotalCount = total
    }
    func complete(expected: Int) -> Bool {
        !invalid && expected > 0 && reportedTotalCount == expected && maximumLoadedCount == expected
    }
}

// 顶部、底部和返回顶部都保留真实的显示回调，避免慢帧跨过三角波的尖点。
// 这里只决定实际滚动目标；位置覆盖、时长、帧预算仍由真实采样独立核验。
func thumbSweepFraction(elapsed: Double, duration: Double) -> Double {
    let progress = min(1, max(0, elapsed / duration))
    if progress <= 0.05 || progress >= 0.95 { return 0 }
    if progress < 0.45 { return (progress - 0.05) / 0.4 }
    if progress <= 0.55 { return 1 }
    return (0.95 - progress) / 0.4
}

func timingStats(_ values: [Double]) -> [String: Double] {
    let sorted = values.filter(\.isFinite).sorted()
    guard !sorted.isEmpty else { return [:] }
    func percentile(_ p: Double) -> Double {
        sorted[min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))]
    }
    return ["median": percentile(0.5), "p95": percentile(0.95), "p99": percentile(0.99), "max": sorted.last!]
}

struct PhaseResult: Codable {
    let phase: String
    let callbacks: Int
    let observedSeconds: Double
    let callbackMS: [String: Double]
    let scrollWorkMS: [String: Double]
    let displayTimestampMS: [String: Double]
    let movedCallbacks: Int
    let scrollSpan: Double
    let maximumExtent: Double
    let scrollRangeCoverage: Double
    let firstDocumentHeight: Double?
    let lastDocumentHeight: Double?
    let firstViewportHeight: Double?
    let lastViewportHeight: Double?
    let firstY: Double?
    let lastY: Double?
    let reachedTop: Bool
    let reachedBottom: Bool
    let gapsOver100MS: Int
    let invalidReasons: [String]
    let measurementValid: Bool
    let withinBudget: Bool
    var passed: Bool { measurementValid && withinBudget }
}

// 仓库验收预算，不作为所有机器的通用 FPS 标准：p95 不超过 2.1 个刷新周期，停顿不超过 100ms。
func evaluatePhase(_ phase: String, samples: [FrameSample], frameBudgetMS: Double, duration: Double) -> PhaseResult {
    let frames = samples.filter { $0.phase == phase }
    let timing = timingStats(frames.map(\.intervalMS))
    let movement = zip(frames, frames.dropFirst()).filter { abs($0.0.y - $0.1.y) > 0.1 }.count
    let ys = frames.map(\.y)
    let span = (ys.max() ?? 0) - (ys.min() ?? 0)
    let extent = frames.map(\.extent).max() ?? 0
    let first = frames.first
    let last = frames.last
    let geometryValid = frames.allSatisfy { frame in
        frame.documentHeight.isFinite && frame.documentHeight > 0
            && frame.viewportHeight.isFinite && frame.viewportHeight > 0
            && abs(max(0, frame.documentHeight - frame.viewportHeight) - frame.extent) <= 2
    }
    let reachedTop = frames.contains { $0.y <= 1 }
    let reachedBottom = frames.contains { $0.extent > 0 && abs($0.extent - $0.y) <= 2 }
    // LazyVStack 的内容高度在冷滚动时会由估算值收敛；按同次实际偏移/高度核对覆盖范围，
    // 不能把早期高估的总高度当成之后必须达到的绝对位置。
    let positions = frames.filter { $0.extent.isFinite && $0.extent > 0 && $0.y.isFinite }
        .map { min(1, max(0, $0.y / $0.extent)) }
    let coverage = (positions.max() ?? 0) - (positions.min() ?? 0)
    let observed = max(0, (frames.last?.time ?? 0) - (frames.first?.time ?? 0))
    var reasons: [String] = []
    if frames.count < 30 { reasons.append("有效回调不足 30 次") }
    if observed < duration * 0.8 { reasons.append("采样时长不足") }
    if frames.contains(where: { !$0.visible }) { reasons.append("测试窗口并非全程可见") }
    if frames.contains(where: \.active) { reasons.append("测试窗口或应用获取了焦点") }
    if frames.contains(where: { !$0.intervalMS.isFinite || $0.intervalMS <= 0 || !$0.time.isFinite
        || !$0.scrollWorkMS.isFinite || $0.scrollWorkMS < 0 || !$0.y.isFinite || !$0.extent.isFinite }) {
        reasons.append("含无效时间或位置")
    }
    if !geometryValid { reasons.append("文档高度、可视高度与滚动范围不一致") }
    if phase != "idle" {
        if movement < 20 { reasons.append("实际滚动不足 20 次") }
        if extent <= 0 { reasons.append("没有可滚动内容") }
        if phase.hasPrefix("thumb") && coverage < 0.8 { reasons.append("未覆盖至少 80% 的滚动范围") }
        if phase.hasPrefix("thumb") && (!reachedTop || !reachedBottom) { reasons.append("未观察到滚动范围两端") }
        if phase == "wheel" && span < min(500, extent * 0.5) { reasons.append("滚轮位移不足") }
    }
    let budgetOK = frameBudgetMS.isFinite && frameBudgetMS > 0
        && (timing["p95"] ?? .infinity) <= frameBudgetMS * 2.1
        && (timing["max"] ?? .infinity) <= 100
    return PhaseResult(phase: phase, callbacks: frames.count, observedSeconds: observed,
                       callbackMS: timing, scrollWorkMS: timingStats(frames.map(\.scrollWorkMS)),
                       displayTimestampMS: timingStats(frames.map(\.displayIntervalMS)),
                       movedCallbacks: movement, scrollSpan: span, maximumExtent: extent, scrollRangeCoverage: coverage,
                       firstDocumentHeight: first?.documentHeight, lastDocumentHeight: last?.documentHeight,
                       firstViewportHeight: first?.viewportHeight, lastViewportHeight: last?.viewportHeight,
                       firstY: first?.y, lastY: last?.y, reachedTop: reachedTop, reachedBottom: reachedBottom,
                       gapsOver100MS: frames.filter { $0.intervalMS > 100 }.count,
                       invalidReasons: reasons, measurementValid: reasons.isEmpty, withinBudget: budgetOK)
}

func runMetricSelfTests() -> Int {
    var failures = 0, assertions = 0
    func check(_ condition: Bool, _ message: String) {
        assertions += 1
        print("\(condition ? "✓" : "✗") \(message)")
        if !condition { failures += 1 }
    }
    check(DisplayReadiness(online: true, active: true, asleep: false, screenLocked: false, sessionOnConsole: true).ready,
          "显示在线、激活、未休眠且会话解锁才允许采样")
    check(!DisplayReadiness(online: true, active: true, asleep: false, screenLocked: true, sessionOnConsole: true).ready,
          "锁屏拒绝采样")
    check(!DisplayReadiness(online: true, active: true, asleep: true, screenLocked: false, sessionOnConsole: true).ready,
          "显示器休眠拒绝采样")
    check(!DisplayReadiness(online: true, active: false, asleep: false, screenLocked: false, sessionOnConsole: true).ready,
          "显示器未激活拒绝采样")
    check(!DisplayReadiness(online: false, active: true, asleep: false, screenLocked: false, sessionOnConsole: true).ready,
          "显示器离线拒绝采样")
    check(!DisplayReadiness(online: true, active: true, asleep: false, screenLocked: false, sessionOnConsole: false).ready,
          "非本地登录会话拒绝采样")
    let budget = 1000.0 / 60
    func fixture(_ phase: String = "thumb-first", visible: Bool = true, active: Bool = false,
                 moving: Bool = true, gap: Double = 1000.0 / 60, count: Int = 120,
                 span: Double = 1000, timeScale: Double = 1) -> [FrameSample] {
        (0..<count).map { i in
            FrameSample(phase: phase, time: Double(i) / 60 * timeScale, intervalMS: gap,
                        displayIntervalMS: budget, scrollWorkMS: 0.2,
                        y: moving ? Double(i) / Double(max(1, count - 1)) * span : 0,
                        extent: 1000, documentHeight: 1200, viewportHeight: 200, visible: visible, active: active)
        }
    }
    func evaluate(_ frames: [FrameSample], phase: String = "thumb-first") -> PhaseResult {
        evaluatePhase(phase, samples: frames, frameBudgetMS: budget, duration: 2)
    }
    check(thumbSweepFraction(elapsed: 0.4, duration: 15) == 0,
          "首次真实采样前顶部留有停留时间")
    check(thumbSweepFraction(elapsed: 7.3, duration: 15) == 1
          && thumbSweepFraction(elapsed: 7.8, duration: 15) == 1,
          "跨过中点的慢帧仍实际滚到并停留在底部")
    check(thumbSweepFraction(elapsed: 14.5, duration: 15) == 0,
          "阶段结束前实际返回顶部并留出取样时间")
    let sweep = stride(from: 0.4, through: 14.9, by: 0.3).map { thumbSweepFraction(elapsed: $0, duration: 15) }
    check(sweep.contains(0) && sweep.contains(1) && sweep.allSatisfy { (0...1).contains($0) },
          "不规则回调时完整扫描两端且不越界")
    check(timingStats([]).isEmpty, "空样本不生成伪造分位数")
    check(timingStats([1,2,3,4])["median"] == 2 && timingStats([1,2,3,4])["p95"] == 4, "分位数采用 nearest rank")
    check(evaluate(fixture()).passed, "可见、未激活、足量滚动样本可通过")
    check(!evaluate([]).measurementValid && !evaluate([]).passed, "零回调不能空跑通过")
    check(!evaluate(fixture(visible: false)).measurementValid, "隐藏或遮挡窗口不能通过")
    check(!evaluate(fixture(active: true)).measurementValid, "抢占焦点不能通过")
    check(!evaluate(fixture(moving: false)).measurementValid, "无实际滚动不能通过")
    check(!evaluate(fixture(count: 20)).measurementValid, "样本数过少不能通过")
    check(!evaluate(fixture(timeScale: 0.1)).measurementValid, "足量但持续时间不足不能通过")
    check(!evaluate(fixture(span: 500)).measurementValid, "拖动未覆盖列表不能通过")
    let changingExtent = fixture().enumerated().map { index, frame in
        let extent = index < 20 ? 3000.0 : 1000.0
        return FrameSample(phase: frame.phase, time: frame.time, intervalMS: frame.intervalMS,
                           displayIntervalMS: frame.displayIntervalMS, scrollWorkMS: frame.scrollWorkMS,
                           y: frame.y / frame.extent * extent, extent: extent,
                           documentHeight: extent + 200, viewportHeight: 200, visible: true, active: false)
    }
    check(evaluate(changingExtent).measurementValid, "冷滚动高度估算变化时按当时实际范围验证覆盖")
    check(evaluate(fixture()).reachedTop && evaluate(fixture()).reachedBottom,
          "记录相对文档高度的顶部和底部边界")
    let inconsistentGeometry = fixture().map { frame in
        FrameSample(phase: frame.phase, time: frame.time, intervalMS: frame.intervalMS,
                    displayIntervalMS: frame.displayIntervalMS, scrollWorkMS: frame.scrollWorkMS,
                    y: frame.y, extent: frame.extent, documentHeight: frame.documentHeight + 80,
                    viewportHeight: frame.viewportHeight, visible: frame.visible, active: frame.active)
    }
    check(!evaluate(inconsistentGeometry).measurementValid, "文档/viewport 高度不一致时拒绝可见验收")
    let incompleteChangingExtent = changingExtent.map { frame in
        FrameSample(phase: frame.phase, time: frame.time, intervalMS: frame.intervalMS,
                    displayIntervalMS: frame.displayIntervalMS, scrollWorkMS: frame.scrollWorkMS,
                    y: frame.y * 0.5, extent: frame.extent, documentHeight: frame.documentHeight,
                    viewportHeight: frame.viewportHeight, visible: true, active: false)
    }
    check(!evaluate(incompleteChangingExtent).measurementValid, "高度变化不能掩盖只滚动半程")
    let hitch = evaluate(fixture(gap: 120))
    check(hitch.measurementValid && !hitch.withinBudget && hitch.gapsOver100MS == 120,
          "有效采样中的长停顿记为性能失败")
    check(!evaluate(fixture(gap: 40)).withinBudget, "p95 超出刷新周期预算不能通过")
    check(!evaluate(fixture(gap: .nan)).measurementValid, "非法时间样本不能通过")
    check(evaluate(fixture("idle", moving: false), phase: "idle").passed, "静止基线无需滚动")
    check(!evaluate(fixture("wheel", span: 100), phase: "wheel").measurementValid, "滚轮需要足够实际位移")
    check(!evaluate(fixture("unrelated")).measurementValid, "其他阶段样本不能填补当前阶段")
    var pagination = PaginationCoverage()
    check(!pagination.complete(expected: 134), "未观察到分页状态不能通过完整列表验收")
    pagination.observe(loaded: 20, total: 134)
    check(!pagination.complete(expected: 134), "仅加载首批不能冒充全部 Provider 验收")
    pagination.observe(loaded: 134, total: 134)
    check(pagination.complete(expected: 134), "确认加载到末页才算完整覆盖")
    check(!pagination.complete(expected: 135), "实际总数不符不能通过")
    pagination.observe(loaded: 135, total: 134)
    check(!pagination.complete(expected: 134), "非法分页计数不能通过")
    print("可见滚动采样自检：\(assertions) 断言，\(failures) 失败")
    return failures
}
