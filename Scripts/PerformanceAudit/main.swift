import Foundation
import KeyDropCore

// 仅构造模拟账本,不读取用户数据、不运行探测/配置同步、不显示窗口。
struct Ledger: Codable { var items: [HistoryEntry] }
final class FailureBox {
    private let lock = NSLock()
    private var message: String?
    func set(_ value: String) { lock.lock(); message = value; lock.unlock() }
    var value: String? { lock.lock(); defer { lock.unlock() }; return message }
}
let home = NSTemporaryDirectory() + "KeyDropPerformance-" + UUID().uuidString
try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
defer { try? FileManager.default.removeItem(atPath: home) }
setenv("KEYDROP_HOME", home, 1)
var checksum = 0
var checks: [Bool] = []
@discardableResult
func measure(_ label: String, iterations: Int = 5, _ work: () throws -> Void) rethrows -> Double {
    var times: [Double] = []
    for _ in 0..<iterations {
        let start = DispatchTime.now().uptimeNanoseconds
        try work()
        times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }
    times.sort()
    let median = times[times.count / 2]
    print(String(format: "%@: %.3f ms (median, n=%d)", label, median, iterations))
    return median
}
func legacyFilter(_ models: [String], query: String) -> [String] {
    guard !query.isEmpty else { return models }
    let q = query.lowercased()
    let matches = models.filter { $0.lowercased().contains(q) }
    let starts = matches.filter { $0.lowercased().hasPrefix(q) }
    return starts + matches.filter { !starts.contains($0) }
}
for size in [1_000, 5_000, 10_000] {
    let models = (0..<size).map { $0.isMultiple(of: 2) ? "model-\($0)-chat" : "vendor/model-\($0)-chat" }
    precondition(ModelSearch.filter(models, query: "model") == legacyFilter(models, query: "model"))
    let old = measure("model search \(size), legacy") { checksum += legacyFilter(models, query: "model").count }
    let new = measure("model search \(size), current") { checksum += ModelSearch.filter(models, query: "model").count }
    if size == 10_000 { checks.append(new < old * 0.3) }
}
let entries = (0..<302).map { i -> HistoryEntry in
    let models = (0..<5).map { "model-\(i)-\($0)" }
    var e = HistoryEntry(id: "fixture-\(i)", ts: Double(i), raw: "fixture", format: "test", name: "Fixture", url: "https://fixture.invalid/v1", model: models[0], models: models, key: "sk-fixture", keyMasked: "fixture", targets: [], ccProviderID: nil, ccRenamedFrom: nil, ccRenamedTo: nil, cpaConfigPath: nil, status: "active", health: "ok")
    e.modelProbeLog = Dictionary(uniqueKeysWithValues: models.map { ($0, (0..<30).map { ProbePoint(t: Double($0), ms: 100, ok: true) }) })
    if i < 20 { e.note = "fixture; fixture; retained" }
    return e
}
let file = URL(fileURLWithPath: home + "/history.json")
let data = try JSONEncoder().encode(Ledger(items: entries))
var fixtureRevision: TimeInterval = 1_700_000_000
func resetFixture() throws {
    try data.write(to: file, options: .atomic)
    fixtureRevision += 1
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: fixtureRevision)], ofItemAtPath: file.path)
}
try resetFixture()
let core = Core()
let store = core.history
precondition(store.snapshot().count == entries.count)
print("Fixture: \(entries.count) records, \(data.count) bytes; no network or user ledger")
func contendedRead(presentation: Bool) throws -> Double {
    let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let holderDone = DispatchSemaphore(value: 0), writerStarted = DispatchSemaphore(value: 0), writerDone = DispatchSemaphore(value: 0)
    let failure = FailureBox()
    let edit = store.snapshot()[0]
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            try FileLock.withLock(file.path + ".keydrop-lock") {
                held.signal(); _ = release.wait(timeout: .now() + 5)
            }
        } catch { failure.set(error.localizedDescription) }
        holderDone.signal()
    }
    guard held.wait(timeout: .now() + 2) == .success else { fatalError("fixture lock failed") }
    DispatchQueue.global(qos: .userInitiated).async {
        writerStarted.signal()
        do { try store.update(edit) } catch { failure.set(error.localizedDescription) }
        writerDone.signal()
    }
    precondition(writerStarted.wait(timeout: .now() + 2) == .success)
    precondition(writerDone.wait(timeout: .now() + 0.05) == .timedOut)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { release.signal() }
    let duration = measure(presentation ? "contended presentation read, current" : "contended UI snapshot, legacy", iterations: 1) {
        checksum += (presentation ? store.presentationSnapshot() : store.snapshot()).count
    }
    precondition(writerDone.wait(timeout: .now() + 5) == .success)
    precondition(holderDone.wait(timeout: .now() + 2) == .success)
    precondition(failure.value == nil)
    return duration
}
let oldRead = try contendedRead(presentation: false)
let newRead = try contendedRead(presentation: true)
checks.append(newRead < 100 && newRead < oldRead * 0.1)
try resetFixture(); _ = store.snapshot()
let oldCompact = try measure("compact 20 notes, legacy per-row writes", iterations: 1) {
    // 此 fixture 中旧压实的逐条 update 路径;规范化结果已知且不涉及过期条目。
    for var e in store.snapshot() where e.note != nil {
        e.note = "fixture; retained"
        try store.update(e)
    }
}
let expectedNotes = Dictionary(uniqueKeysWithValues: store.snapshot().map { ($0.id, $0.note) })
try resetFixture(); _ = store.snapshot()
let newCompact = measure("compact 20 notes, current batch", iterations: 1) {
    let lines = core.compactLedger()
    precondition(lines.count == 1 && lines[0].contains("20 条"))
    checksum += lines.count
}
precondition(Dictionary(uniqueKeysWithValues: store.snapshot().map { ($0.id, $0.note) }) == expectedNotes)
precondition(core.compactLedger().isEmpty)
checks.append(newCompact < oldCompact * 0.5)
print("Checksum: \(checksum)")
if CommandLine.arguments.contains("--check") {
    print(checks.allSatisfy { $0 } ? "PASS: search, contention and compaction budgets" : "FAIL: performance budget exceeded")
    exit(checks.allSatisfy { $0 } ? 0 : 1)
}
