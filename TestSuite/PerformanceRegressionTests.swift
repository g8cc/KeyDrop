import Foundation
import KeyDropCore

private final class PerformanceBox<T> {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    func set(_ value: T) { lock.lock(); defer { lock.unlock() }; stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
}

enum PerformanceRegressionTests {
    private struct Ledger: Codable { var items: [HistoryEntry] }

    static func run(_ h: Harness) {
        h.runSuite("Performance.model search preserves stable prefix ranking") { t in
            func reference(_ models: [String], _ query: String) -> [String] {
                guard !query.isEmpty else { return models }
                let matches = models.filter { $0.lowercased().contains(query.lowercased()) }
                let starts = matches.filter { $0.lowercased().hasPrefix(query.lowercased()) }
                return starts + matches.filter { !starts.contains($0) }
            }
            let models = ["vendor/GPT-4o", "gpt-4o-mini", "GPT-4o", "claude-sonnet", "gpt-4o-mini", "中文模型", "厂商/中文", "İmage", "", " model"]
            for query in ["", "gpt", "GPT-4O", "claude", "vendor/", "中", "İ", " ", "no-match"] {
                t.equal(ModelSearch.filter(models, query: query), reference(models, query), "排序/大小写/重复项/Unicode 保持兼容")
            }
            t.equal(ModelSearch.filter([], query: "a"), [])
            let large = (0..<10_000).map { $0.isMultiple(of: 2) ? "model-\($0)" : "vendor/model-\($0)" }
            t.equal(ModelSearch.filter(large, query: "model"), large.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element) + large.enumerated().filter { !$0.offset.isMultiple(of: 2) }.map(\.element), "万模型目录仍完整且顺序稳定")
        }
        h.runSuite("Performance.presentation snapshot publishes only committed state") { t in
            let env = try TestEnv("presentation-snapshot"); defer { env.cleanup() }
            let store = HistoryStore()
            t.expect(store.presentationSnapshot().isEmpty, "首次空账本")
            var e = HistoryTests.entry("display-fixture", ts: 1)
            e.note = "original"
            try store.append(e)
            t.equal(store.presentationSnapshot().first?.note, "original")
            var copy = store.presentationSnapshot()
            copy[0].note = "local copy"
            t.equal(store.presentationSnapshot().first?.note, "original", "显示快照具有值语义")
            e.note = "committed"
            try store.update(e)
            t.equal(store.presentationSnapshot().first?.note, "committed")
            var external = store.snapshot()
            external[0].note = "external"
            let file = URL(fileURLWithPath: env.dir + "/home/history.json")
            try JSONEncoder().encode(Ledger(items: external)).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: file.path)
            t.equal(store.presentationSnapshot().first?.note, "committed", "body 读取不做文件 IO")
            t.equal(store.snapshot().first?.note, "external", "权威读消费外部变更")
            t.equal(store.presentationSnapshot().first?.note, "external", "成功重载发布给显示端")
            try Data("{broken".utf8).write(to: file, options: .atomic)
            e.note = "must not publish"
            do { try store.update(e); t.expect(false, "损坏账本必须拒绝写入") }
            catch { t.expect(true, "保留既有损坏保护") }
            t.equal(store.presentationSnapshot().first?.note, "external", "失败写入不发布半成品")
            t.equal(try String(contentsOf: file), "{broken")
            let emptyEnv = try TestEnv("presentation-empty"); defer { emptyEnv.cleanup() }
            let empty = HistoryStore()
            try empty.append(e)
            emptyEnv.write("home/history.json", "")
            _ = empty.snapshot()
            t.expect(empty.presentationSnapshot().isEmpty, "确认的空文件发布空快照")
        }
        h.runSuite("Performance.presentation publishes file-side duplicate survivors") { t in
            let env = try TestEnv("presentation-dedup"); defer { env.cleanup() }
            let dir = env.dir + "/home"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let file = URL(fileURLWithPath: dir + "/history.json")
            let initial = HistoryTests.entry("dedup-original", ts: 1)
            func write(_ items: [HistoryEntry]) throws {
                try JSONEncoder().encode(Ledger(items: items)).write(to: file, options: .atomic)
                // 重现外部记录尚未被普通 mtime 读取消费,只能由锁内最终查重认领的路径。
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: file.path)
            }
            try write([initial])
            let store = HistoryStore()
            var survivor = HistoryTests.entry("dedup-survivor", ts: 2)
            survivor.key = "sk-dedup-shared-fixture"
            try write([initial, survivor])
            var incoming = HistoryTests.entry("dedup-incoming", ts: 3)
            incoming.key = survivor.key
            t.equal(try store.appendDedupByKey(incoming)?.id, survivor.id)
            t.equal(Set(store.presentationSnapshot().map(\.id)), Set([initial.id, survivor.id]), "文件侧幸存者立即进入显示快照")
            t.equal(HistoryStore().snapshot().count, 2, "不写入重复记录")
        }
        h.runSuite("Performance.directory watcher publishes external changes for presentation readers") { t in
            let env = try TestEnv("presentation-watcher"); defer { env.cleanup() }
            let store = HistoryStore()
            var e = HistoryTests.entry("display-watch-fixture", ts: 1)
            try store.append(e)
            let notified = DispatchSemaphore(value: 0)
            store.onExternalChange = { notified.signal() }
            e.note = "external change"
            e.probeEnabled = false
            try JSONEncoder().encode(Ledger(items: [e])).write(to: URL(fileURLWithPath: env.dir + "/home/history.json"), options: .atomic)
            t.equal(notified.wait(timeout: .now() + 3), .success, "无 UI 轮询时监听仍触发刷新")
            t.equal(store.presentationSnapshot().first?.note, "external change")
            t.equal(store.presentationSnapshot().first?.isProbeEnabled, false)
        }
        h.runSuite("Performance.presentation read never waits behind a blocked writer") { t in
            let env = try TestEnv("presentation-lock"); defer { env.cleanup() }
            let store = HistoryStore()
            var e = HistoryTests.entry("display-lock-fixture", ts: 1)
            e.note = "before"
            try store.append(e)
            e.note = "after"
            let edited = e
            let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let holderDone = DispatchSemaphore(value: 0), writerStarted = DispatchSemaphore(value: 0)
            let writerDone = DispatchSemaphore(value: 0), readDone = DispatchSemaphore(value: 0)
            let error = PerformanceBox<String?>(nil), read = PerformanceBox<[HistoryEntry]>([])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try FileLock.withLock(env.dir + "/home/history.json.keydrop-lock") {
                        held.signal(); _ = release.wait(timeout: .now() + 5)
                    }
                } catch let failure { error.set(failure.localizedDescription) }
                holderDone.signal()
            }
            t.equal(held.wait(timeout: .now() + 2), .success)
            DispatchQueue.global(qos: .userInitiated).async {
                writerStarted.signal()
                do { try store.update(edited) } catch let failure { error.set(failure.localizedDescription) }
                writerDone.signal()
            }
            t.equal(writerStarted.wait(timeout: .now() + 2), .success)
            t.equal(writerDone.wait(timeout: .now() + 0.05), .timedOut, "写入被外部文件锁挡住")
            DispatchQueue.global(qos: .userInitiated).async { read.set(store.presentationSnapshot()); readDone.signal() }
            let readableWhileLocked = readDone.wait(timeout: .now() + 0.5)
            release.signal()
            t.equal(writerDone.wait(timeout: .now() + 3), .success)
            t.equal(holderDone.wait(timeout: .now() + 2), .success)
            if readableWhileLocked == .timedOut { _ = readDone.wait(timeout: .now() + 2) }
            t.equal(readableWhileLocked, .success, "UI 显示快照不得等待写锁/flock")
            t.equal(read.value.first?.note, "before", "写入未完成时保持上一次完整状态")
            t.equal(store.presentationSnapshot().first?.note, "after", "成功提交后原子发布新状态")
            t.equal(error.value, nil)
        }
        h.runSuite("Performance.compaction batches notes and preserves current fields") { t in
            let env = try TestEnv("compact-batch"); defer { env.cleanup() }
            let core = Core()
            var entries = (0..<20).map { i -> HistoryEntry in
                var e = HistoryTests.entry("compact-\(i)", ts: Double(i))
                e.note = "duplicate; duplicate; retained"
                e.probeEnabled = false
                e.modelProbeLog = ["fixture": [ProbePoint(t: 1, ms: 10, ok: true)]]
                return e
            }
            let dir = env.dir + "/home"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let file = URL(fileURLWithPath: dir + "/history.json")
            try JSONEncoder().encode(Ledger(items: entries)).write(to: file)
            _ = core.history.snapshot()
            let lines = core.compactLedger().joined(separator: "\n")
            t.contains(lines, "20 条条目的备注")
            let saved = core.history.snapshot()
            t.equal(saved.count, 20)
            t.equal(Set(saved.compactMap(\.updatedAt)).count, 1, "一批备注在同一次提交中更新时间")
            for e in saved {
                t.equal(e.note, "duplicate; retained")
                t.equal(e.isProbeEnabled, false, "不改变禁止探测策略")
                t.equal(e.modelProbeLog?["fixture"]?.count, 1, "不回滚探测历史")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            t.expect(core.compactLedger().isEmpty, "重复压实无变化")
            t.equal((try FileManager.default.attributesOfItem(atPath: file.path))[.modificationDate] as? Date, attrs[.modificationDate] as? Date, "无变化时不写盘")
            entries[0].note = "needs; needs; normalization"
            try JSONEncoder().encode(Ledger(items: entries)).write(to: file, options: .atomic)
            _ = core.history.snapshot()
            let committed = core.history.presentationSnapshot()
            env.write("home/history.json", "{corrupted")
            t.contains(core.compactLedger().joined(separator: "\n"), "写入失败")
            t.equal(core.history.presentationSnapshot().map(\.note), committed.map(\.note), "整批失败回滚且不发布部分归一结果")
            t.equal(env.read("home/history.json"), "{corrupted")
            entries[0].note = "recovered"
            try JSONEncoder().encode(Ledger(items: entries)).write(to: file, options: .atomic)
            // 账本读取失败有 5s 退避:验证修复后恢复,也避免共享实例把退避带入下一套件。
            let deadline = Date().addingTimeInterval(6)
            while core.history.snapshot().first(where: { $0.id == entries[0].id })?.note != "recovered", Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            t.equal(core.history.presentationSnapshot().first(where: { $0.id == entries[0].id })?.note, "recovered")
        }
        h.runSuite("Performance.compaction rechecks concurrent edits after taking file lock") { t in
            let env = try TestEnv("compact-concurrent"); defer { env.cleanup() }
            let core = Core()
            var e = HistoryTests.entry("compact-latest", ts: 1)
            e.note = "old; old"
            e.status = "deleted"
            e.deletedAt = Date().timeIntervalSince1970 - 40 * 86400
            let dir = env.dir + "/home"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let file = URL(fileURLWithPath: dir + "/history.json")
            try JSONEncoder().encode(Ledger(items: [e])).write(to: file)
            _ = core.history.snapshot()
            let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            let result = PerformanceBox<[String]>([])
            try FileLock.withLock(file.path + ".keydrop-lock") {
                DispatchQueue.global(qos: .userInitiated).async {
                    started.signal(); result.set(core.compactLedger()); done.signal()
                }
                t.equal(started.wait(timeout: .now() + 2), .success)
                t.equal(done.wait(timeout: .now() + 0.05), .timedOut)
                // 模拟持有文件锁的另一写入者完成一次编辑。
                e.status = "active"
                e.note = "latest; latest; retained"
                e.modelProbeLog = ["new-model": [ProbePoint(t: 2, ms: 5, ok: true)]]
                try JSONEncoder().encode(Ledger(items: [e])).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 11)], ofItemAtPath: file.path)
            }
            t.equal(done.wait(timeout: .now() + 3), .success)
            let saved = core.history.snapshot().first
            t.equal(saved?.status, "active", "不得把锁等待期间恢复的活跃记录归档")
            t.equal(saved?.key, e.key)
            t.equal(saved?.raw, e.raw)
            t.equal(saved?.note, "latest; retained", "基于最新备注归一")
            t.equal(saved?.modelProbeLog?["new-model"]?.count, 1)
            t.expect(!result.value.joined().contains("审计桩"), "活跃记录不报告归档")
        }
    }
}
