import Foundation
import CryptoKit
import KeyDropCore

/// 缓存不得改变凭据来源、配置摘要、值复制语义或外部文件的实时读取。
enum HistoryIdentityTests {
    private static func referenceKeys(_ entry: HistoryEntry) -> [String] {
        let explicit = entry.key?.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates: [String]
        if let pool = entry.poolKeys { candidates = pool }
        else if entry.isCredentialPool || explicit?.isEmpty != false {
            candidates = Parser.extractAllKeys(entry.raw)
            if candidates.isEmpty, let parsed = try? Parser.parse(entry.raw), let key = parsed.key {
                candidates = [key]
            }
        } else { candidates = [] }
        if let explicit, !explicit.isEmpty {
            candidates = entry.isCredentialPool ? [explicit] + candidates.dropFirst() : [explicit]
        }
        var seen = Set<String>()
        return candidates.compactMap {
            let key = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !key.isEmpty && seen.insert(key).inserted ? key : nil
        }
    }

    private static func referenceID(_ entry: HistoryEntry) throws -> String {
        let values = [entry.url ?? "", entry.apiStyle ?? "openai",
                      entry.targets.contains("cpa") ? (entry.cpaConfigPath ?? "cpa") : ""] + referenceKeys(entry)
        return SHA256.hash(data: try JSONEncoder().encode(values)).map { String(format: "%02x", $0) }.joined()
    }

    static func run(_ h: Harness) {
        h.runSuite("HistoryIdentity.cached and uncached results agree after every input edit") { t in
            var entry = HistoryTests.entry("identity-cache", ts: 1)
            entry.key = nil
            entry.format = "cpa-multikey"
            entry.raw = "https://fixture.invalid/v1\nsk-cache-aaaaaaaaaaaaaaaaaaaaaaaa\nsk-cache-bbbbbbbbbbbbbbbbbbbbbbbb"
            let original = entry
            let edits: [(inout HistoryEntry) -> Void] = [
                { $0.raw = "https://other.invalid/v1\nsk-cache-cccccccccccccccccccccccc" },
                { $0.key = " sk-cache-replacement111111111111 " },
                { $0.poolKeys = [" sk-cache-dddddddddddddddddddddddd ", "sk-cache-eeeeeeeeeeeeeeeeeeeeeeee", "sk-cache-eeeeeeeeeeeeeeeeeeeeeeee"] },
                { $0.poolKeys = [] },
                { $0.poolKeys = nil },
                { $0.format = "test" },
                { $0.key = nil },
                { $0.raw = "" },
                { $0.url = "https://changed.invalid/v1" },
                { $0.apiStyle = "anthropic" },
                { $0.targets = ["cpa"] },
                { $0.cpaConfigPath = "/tmp/fixture-cpa.yaml" },
                { $0.cpaConfigPath = "/tmp/another-fixture-cpa.yaml" },
                { $0.targets = [] },
                { $0.url = nil; $0.apiStyle = nil },
                { $0.raw = "sk-cache-ffffffffffffffffffffffff"; $0.key = "" }
            ]
            for edit in edits {
                _ = entry.credentialKeys; _ = entry.probeConfigurationID
                edit(&entry)
                for value in [entry, original, entry] {
                    t.equal(value.credentialKeys, referenceKeys(value), "副本共享缓存时凭据仍来自各自的当前输入")
                    t.equal(value.probeConfigurationID, try referenceID(value), "摘要必须逐字节兼容原有探测证据")
                }
            }
            var canonical = original
            canonical.url = "https://changed.invalid/v1"
            var alias = canonical
            alias.url = "https://changed.invalid/v1/chat/completions?fixture=1"
            t.equal(alias.probeConfigurationID, canonical.probeConfigurationID, "地址规范化仍复用原有探测身份")
            for key in ["", "sk-fixture", "中文凭据", String(repeating: "a", count: 512)] {
                let expected = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
                t.equal(HistoryEntry.credentialID(key), expected, "快速十六进制编码保持 SHA256 身份不变")
            }
        }
        h.runSuite("HistoryIdentity.cache is transient and copied edits invalidate probe evidence") { t in
            var entry = HistoryTests.entry("identity-evidence", ts: 1)
            entry.model = "fixture-chat"; entry.models = ["fixture-chat"]
            entry.healthAt = 2
            entry.modelProbeLog = entry.scopedProbePoints(["fixture-chat": ProbePoint(t: 2, ms: 1, ok: true)]).mapValues { [$0] }
            t.equal(entry.availability, .available)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let before = try encoder.encode(entry)
            for _ in 0..<20 { _ = entry.probeConfigurationID; _ = entry.richTooltip }
            t.equal(try encoder.encode(entry), before, "缓存不进入账本或迁移载荷")
            let decoded = try JSONDecoder().decode(HistoryEntry.self, from: before)
            t.equal(decoded.probeConfigurationID, entry.probeConfigurationID)
            var copy = decoded
            copy.key = "sk-fixture-new-current-credential"
            t.equal(copy.availability, .unverified, "换 key 后不得复用旧模型证据")
            t.equal(decoded.availability, .available, "编辑副本不能改变原记录证据")
            copy = decoded; copy.url = "https://new.invalid/v1"
            t.equal(copy.availability, .unverified, "换上游后不得复用旧模型证据")
            copy = decoded; copy.probeEnabled = false
            t.equal(copy.availability, .probeDisabled, "缓存不得绕过禁用探测策略")
        }
        h.runSuite("HistoryIdentity.file fallback never caches file contents or missing files") { t in
            let env = try TestEnv("identity-file-fallback"); defer { env.cleanup() }
            try FileManager.default.createDirectory(atPath: env.dir, withIntermediateDirectories: true)
            let file = URL(fileURLWithPath: env.dir + "/provider:fixture.txt")
            var entry = HistoryTests.entry("identity-file", ts: 1)
            entry.key = nil; entry.raw = file.path
            t.equal(entry.credentialKeys, referenceKeys(entry), "缺失文件仍遵循原有解析规则，不缓存失败")
            try "https://fixture.invalid/v1\nsk-file-aaaaaaaaaaaaaaaaaaaaaaaa".write(to: file, atomically: true, encoding: .utf8)
            t.equal(entry.credentialKeys, ["sk-file-aaaaaaaaaaaaaaaaaaaaaaaa"], "文件出现后立即可读")
            let oldID = entry.probeConfigurationID
            try "https://fixture.invalid/v1\nsk-file-bbbbbbbbbbbbbbbbbbbbbbbb".write(to: file, atomically: true, encoding: .utf8)
            t.equal(entry.credentialKeys, ["sk-file-bbbbbbbbbbbbbbbbbbbbbbbb"], "同一路径覆盖后立即读取新凭据")
            t.expect(entry.probeConfigurationID != oldID, "文件凭据变更也会改变探测身份")
            try FileManager.default.removeItem(at: file)
            t.equal(entry.credentialKeys, referenceKeys(entry), "文件删除后不保留文件中曾读取的旧凭据")
        }
        h.runSuite("HistoryIdentity.concurrent readers and edited copies retain value semantics") { t in
            var seed = HistoryTests.entry("identity-concurrent", ts: 1)
            seed.key = nil; seed.format = "cpa-multikey"
            let base = seed
            let lock = NSLock(); var failures = 0
            DispatchQueue.concurrentPerform(iterations: 100) { i in
                var copy = base
                copy.raw = "https://fixture.invalid/v1\nsk-concurrent-\(i)-abcdefghijklmnopqrstuvwx"
                copy.url = "https://fixture-\(i).invalid/v1"
                let expectedKeys = referenceKeys(copy)
                let expectedID = try! referenceID(copy)
                for _ in 0..<5 where copy.credentialKeys != expectedKeys || copy.probeConfigurationID != expectedID {
                    lock.lock(); failures += 1; lock.unlock()
                }
            }
            t.equal(failures, 0, "并发读取共享缓存时不得串用另一副本的凭据/摘要")
        }
    }
}
