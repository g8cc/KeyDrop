import Foundation
import KeyDropCore

/// Counts actual loopback HTTP requests; assertions never contact a user's provider.
private final class ProbePolicyServer {
    let listener: TCPServer
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let stall: Bool
    private let lock = NSLock()
    private var requests = 0
    var base: String { "http://127.0.0.1:\(listener.port)/v1" }
    var count: Int { lock.lock(); defer { lock.unlock() }; return requests }

    init(stall: Bool = false) throws {
        listener = try TCPServer()
        self.stall = stall
        let listener = listener
        Thread.detachNewThread { [weak self] in
            while let client = listener.accept() {
                Thread.detachNewThread { [weak self] in self?.handle(client) }
            }
        }
    }
    private func handle(_ client: SocketClient) {
        defer { client.close() }
        guard let request = client.readRequest() else { return }
        lock.lock(); requests += 1; lock.unlock()
        entered.signal()
        if stall { _ = release.wait(timeout: .now() + 8) }
        let body: String
        if request.hasPrefix("GET ") {
            body = #"{"data":[{"id":"gpt-probe-policy"}]}"#
        } else {
            body = #"{"choices":[{"message":{"role":"assistant","content":"42"}}],"output":[{"type":"message","content":[{"type":"output_text","text":"42"}]}]}"#
        }
        client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
    }
}

enum ProbePolicyTests {
    private static func record(_ id: String, server: ProbePolicyServer) -> HistoryEntry {
        var entry = HistoryTests.entry(id, ts: 1)
        entry.url = server.base
        entry.key = "sk-probe-policy-\(id)"
        entry.model = "gpt-probe-policy"
        entry.models = ["gpt-probe-policy"]
        entry.targets = []
        return entry
    }

    static func run(_ h: Harness) {
        h.runSuite("ProbePolicy.legacy default persistence and explicit grouping") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            var entry = record("policy-roundtrip", server: server)
            t.expect(entry.isProbeEnabled, "旧记录默认继续探测")
            entry.health = "ok"
            entry.probeLog = [ProbePoint(t: 1, ms: 1, ok: true)]
            let old = try JSONEncoder().encode(entry)
            t.expect(try JSONDecoder().decode(HistoryEntry.self, from: old).isProbeEnabled, "旧 JSON 无字段仍启用")
            entry.targets = ["ccswitch-opencode", "cpa", "dsh", "grok", "magpie"]
            entry.ccProviderID = "cc-provider-policy"
            entry.cpaConfigPath = "/tmp/keydrop-policy-cpa.yaml"
            entry.grokConfigPath = "/tmp/keydrop-policy-grok.json"
            entry.magpieDestinationID = "magpie-policy"
            let originalTargets = entry.targets
            let originalCCProviderID = entry.ccProviderID
            let originalCPAConfigPath = entry.cpaConfigPath
            let originalGrokConfigPath = entry.grokConfigPath
            let originalMagpieDestinationID = entry.magpieDestinationID
            try core.history.append(entry)
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: false)
            let saved = HistoryStore().find(idPrefix: entry.id)!
            t.expect(!saved.isProbeEnabled, "重启后仍禁用")
            t.equal(saved.targets, originalTargets, "停止探测不删除转发目标")
            t.equal(saved.ccProviderID, originalCCProviderID, "停止探测保留 cc-switch 归属")
            t.equal(saved.cpaConfigPath, originalCPAConfigPath, "停止探测保留 CPA 配置归属")
            t.equal(saved.grokConfigPath, originalGrokConfigPath, "停止探测保留 Grok 配置归属")
            t.equal(saved.magpieDestinationID, originalMagpieDestinationID, "停止探测保留 Magpie 归属")
            t.equal(saved.probeLog?.count, 1, "禁用保留历史轨迹")
            t.equal(saved.availability, .probeDisabled, "禁用不冒充当前可用")
            t.expect(!saved.healthColor.ok, "禁用不显示可用绿灯")
            let sections = HistorySections([saved])
            t.equal(sections.probeDisabled.count, 1)
            t.equal(sections.available.count + sections.unverified.count + sections.attention.count, 0)
            t.equal(sections.okCount, 0)
            t.equal(HistorySections([saved], query: "unmatched").probeDisabled.count, 0)
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: true)
            t.expect(core.history.find(idPrefix: entry.id)!.isProbeEnabled, "可重新启用")
            t.equal(server.count, 0, "切换开关本身不发请求")
        }
        h.runSuite("ProbePolicy.disabled manual paths send zero requests") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            var entry = record("policy-manual", server: server)
            entry.probeEnabled = false
            try core.history.append(entry)
            let paths: [() throws -> Void] = [
                { _ = try core.testEntry(entryIDPrefix: entry.id) },
                { _ = try core.refreshModels(entryIDPrefix: entry.id) },
                { _ = try core.probeModels(entryIDPrefix: entry.id) },
                { _ = try core.verifyModelAuthenticity(entryIDPrefix: entry.id) },
                { _ = try core.probeAuthenticity(entryIDPrefix: entry.id) },
                { _ = try core.previewAuthenticity(entryIDPrefix: entry.id, key: "sk-new-unpersisted", model: "gpt-probe-policy") }
            ]
            for path in paths {
                do { try path(); t.expect(false, "禁用入口必须拒绝") }
                catch { t.contains(error.localizedDescription, "禁用探测") }
            }
            // Defense in depth: direct utility calls and indirect Codex protocol checks cannot bypass the ledger.
            _ = APITester.test(url: server.base, key: entry.key!, timeout: 1)
            _ = APITester.testModelChat(base: server.base, key: entry.key!, model: "gpt-probe-policy", timeout: 1)
            _ = APITester.checkBalance(url: server.base, key: entry.key!, timeout: 1)
            _ = AuthenticityProbe.run(base: server.base, key: entry.key!, model: "gpt-probe-policy", proxy: nil, timeout: 1)
            let imageProbe = ImageAPI.probe(baseURL: server.base, key: entry.key!, timeout: 1)
            t.expect(!imageProbe.supported, "生图能力探测也遵守 provider 禁用")
            t.contains(imageProbe.detail, "禁用探测")
            t.equal(server.count, 0, "所有手动和底层入口零请求")
            t.equal(core.history.find(idPrefix: entry.id)?.healthAt, entry.healthAt, "不伪造探测时间")
        }
        h.runSuite("ProbePolicy.scan skips disabled pool and missing cc provider only") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            var disabled = record("policy-pool", server: server)
            disabled.probeEnabled = false
            disabled.format = "cpa-multikey"
            disabled.poolKeys = [disabled.key!, "sk-policy-pool-second"]
            disabled.key = nil
            disabled.targets = ["ccswitch-opencode", "cpa"]
            disabled.ccProviderID = "missing-provider"
            try core.history.append(disabled)
            let enabled = record("policy-enabled-same-endpoint", server: server)
            try core.history.append(enabled)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.equal(done.wait(timeout: .now() + 10), .success)
            t.expect(server.count > 0, "同地址其他凭据照常探测")
            let current = core.history.find(idPrefix: disabled.id)!
            t.equal(current.healthAt, disabled.healthAt, "禁用条目不写探测时间")
            t.equal(current.credentialProbeLog?.count, nil, "禁用池不轮换探测")
            t.equal(current.viaCPAAt, nil, "禁用池不测 CPA 转发链路")
            t.equal(current.ccMissing, disabled.ccMissing, "对账不发起隐式探测")
            t.expect(core.history.find(idPrefix: enabled.id)?.healthAt != nil, "启用条目产生真实探测证据")
        }
        h.runSuite("ProbePolicy.single key no-probe import and manual editing") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            try CCSwitchWriterTests.createSchema(env)
            setenv("KEYDROP_FAKE_CC_RUNNING", "0", 1)
            defer { setenv("KEYDROP_FAKE_CC_RUNNING", "1", 1) }
            let raw = "\(server.base) sk-probe-policy-imported gpt-probe-policy"
            let outcome = try core.add(raw: raw, ccOverride: true, grokOverride: false, cpaOverride: false,
                                       dshOverride: false, magpieOverride: false, appType: "codex", appTypeForced: true, allowProbes: false)
            t.expect(outcome.ok, "不探测也能写入配置: " + outcome.lines.joined(separator: " | "))
            t.expect(!outcome.entry.isProbeEnabled, "禁用跟随 provider 持久化")
            t.equal(outcome.entry.availability, .probeDisabled)
            t.equal(outcome.entry.healthAt, nil)
            t.equal(server.count, 0, "首次导入零探测，包括 Codex 协议探测")
            _ = try core.editEntry(entryIDPrefix: outcome.entry.id, models: ["gpt-manual-policy"],
                                   name: "manual-no-probe", key: "sk-probe-policy-rotated")
            let edited = core.history.find(idPrefix: outcome.entry.id)!
            t.equal(edited.models, ["gpt-manual-policy"])
            t.equal(edited.key, "sk-probe-policy-rotated")
            t.expect(!edited.isProbeEnabled, "编辑不重新启用探测")
            t.equal(server.count, 0, "编辑模型、轮换凭据、同步 Codex 均零探测")
            let repeated = try core.add(raw: "\(server.base) sk-probe-policy-rotated gpt-manual-policy", ccOverride: true,
                                        grokOverride: false, cpaOverride: false, dshOverride: false,
                                        magpieOverride: false, appType: "codex", appTypeForced: true)
            t.expect(!repeated.entry.isProbeEnabled, "重复导入不自动解除账号保护")
            t.equal(server.count, 0)
            let moved = try ProbePolicyServer()
            let relocated = try core.add(raw: "\(moved.base) sk-probe-policy-rotated gpt-manual-policy", ccOverride: true,
                                         grokOverride: false, cpaOverride: false, dshOverride: false,
                                         magpieOverride: false, force: true, appType: "codex", appTypeForced: true)
            t.expect(relocated.ok, "禁用时仍可手动迁移 provider 地址")
            t.equal(core.history.find(idPrefix: relocated.entry.id)?.url.flatMap(URL.init(string:))?.port, moved.listener.port, "新地址确实保存")
            t.expect(!relocated.entry.isProbeEnabled, "强制换地址仍保留禁用")
            t.equal(moved.count, 0, "新地址的间接协议检查也必须零请求")
        }
        h.runSuite("ProbePolicy.multi key no-probe import and legacy replay") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            env.write("cpa-config.yaml", "port: 8317\n")
            let server = try ProbePolicyServer()
            let core = Core()
            let outcome = try core.add(raw: "\(server.base)\nsk-probe-pool-import-one\nsk-probe-pool-import-two\ngpt-probe-policy",
                                       ccOverride: false, grokOverride: false, cpaOverride: true, dshOverride: false,
                                       magpieOverride: false, models: ["gpt-probe-policy"], allowProbes: false)
            t.expect(outcome.ok, "导入成功")
            t.expect(!outcome.entry.isProbeEnabled, "禁用状态保留")
            t.equal(outcome.entry.credentialKeys.count, 2, "没有验证不剔除池成员")
            t.equal(server.count, 0, "多凭据首次导入零探测")
            var legacy = outcome.entry
            legacy.poolKeys = nil
            try core.history.update(legacy)
            _ = core.replayArtifacts()
            t.equal(server.count, 0, "旧 raw 池重放不重新认证")
            t.expect(!core.history.find(idPrefix: legacy.id)!.isProbeEnabled, "重放保留禁用状态")
        }
        h.runSuite("ProbePolicy.disabling cancels inflight and rejects stale result") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer(stall: true)
            let core = Core()
            let entry = record("policy-inflight", server: server)
            try core.history.append(entry)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? core.testEntry(entryIDPrefix: entry.id)
                done.signal()
            }
            t.equal(server.entered.wait(timeout: .now() + 3), .success, "请求进入阻塞服务")
            let start = Date()
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: false)
            t.equal(done.wait(timeout: .now() + 3), .success, "禁用后不等原网络超时")
            t.expect(Date().timeIntervalSince(start) < 3, "及时结束等待")
            t.equal(server.count, 1, "禁止后续回退、重试和其他模型请求")
            let disabled = core.history.find(idPrefix: entry.id)!
            t.equal(disabled.healthAt, entry.healthAt, "取消不写失败时间")
            t.equal(disabled.probeLog?.count, entry.probeLog?.count, "取消不写伪失败点")
            t.equal(disabled.availability, .probeDisabled)
            server.release.signal()
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: true)
            t.expect(core.history.find(idPrefix: entry.id)!.isProbeEnabled, "重新启用成功")
        }
        h.runSuite("ProbePolicy.reenable allows new evidence but rejects an earlier policy generation") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            var entry = record("policy-generation", server: server)
            try core.history.append(entry)
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: false)
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: true)
            entry.health = "dead"
            entry.healthAt = Date().timeIntervalSince1970
            try core.history.mergeHealth([entry], at: entry.healthAt!)
            t.equal(core.history.find(idPrefix: entry.id)?.healthAt, nil, "快速关闭再开启也不接收旧结果")
            try core.history.appendProbePoint(id: entry.id, ok: false, ms: nil, cpa: nil, at: 1)
            try core.history.appendModelProbePoints(id: entry.id, points: ["gpt-probe-policy": ProbePoint(t: 1, ms: nil, ok: false)])
            t.equal(core.history.find(idPrefix: entry.id)?.probeLog?.count, nil, "低层追加也拒绝旧一轮 key 点")
            t.equal(core.history.find(idPrefix: entry.id)?.modelProbeLog?.count, nil, "低层追加也拒绝旧一轮模型点")
            _ = try core.testEntry(entryIDPrefix: entry.id)
            t.expect(server.count > 0, "重新开启后真实探测恢复")
            t.expect(core.history.find(idPrefix: entry.id)?.healthAt != nil, "新一轮证据正常保存")
        }
        h.runSuite("ProbePolicy.background CPA request is cancelled with provider") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let upstream = try ProbePolicyServer()
            let cpa = try ProbePolicyServer(stall: true)
            env.write("cpa-config.yaml", "port: \(cpa.listener.port)\napi-keys:\n  - sk-cpa-policy-fixture\n")
            let core = Core()
            var entry = record("policy-cpa-cancel", server: upstream)
            entry.targets = ["cpa"]
            entry.cpaConfigPath = env.dir + "/cpa-config.yaml"
            try core.history.append(entry)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { core.scanHealth(staleAfter: 0) { _ in done.signal() } }
            t.equal(cpa.entered.wait(timeout: .now() + 5), .success, "后台扫描进入 CPA 转发请求")
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: false)
            t.equal(done.wait(timeout: .now() + 3), .success, "CPA 使用聚合 key 时也能取消")
            t.equal(core.history.find(idPrefix: entry.id)?.healthAt, nil, "取消 CPA 不写部分健康结果")
            t.equal(cpa.count, 1)
            cpa.release.signal()
        }
        h.runSuite("ProbePolicy.export and migration retain protection") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            var entry = record("policy-transfer", server: server)
            let enabledFingerprint = LedgerCrypto.ledgerFingerprint([entry])
            entry.probeEnabled = false
            t.expect(enabledFingerprint != LedgerCrypto.ledgerFingerprint([entry]), "禁用设置参与自动同步指纹")
            try core.history.append(entry)
            let data = try core.exportLedger(passphrase: "policy-test-passphrase")
            let payloadData = try LedgerCrypto.open(data, passphrase: "policy-test-passphrase")
            let payload = try JSONDecoder().decode(LedgerPayload.self, from: payloadData)
            t.equal(payload.schemaVersion, 2, "旧版本必须拒绝带保护设置的新账本，不能静默忽略")
            t.expect(payload.entries.contains { $0.id == entry.id && !$0.isProbeEnabled }, "加密导出保留保护")
            t.equal(server.count, 0, "导出不请求上游")
            var stale = entry
            stale.probeEnabled = true
            try core.history.updateAll([stale])
            t.expect(!core.history.find(idPrefix: entry.id)!.isProbeEnabled, "批量写入不能解除禁用")
            let destination = try TestEnv(); defer { destination.cleanup() }
            _ = try Core().importLedger(data, passphrase: "policy-test-passphrase")
            t.expect(Core().history.find(idPrefix: entry.id)?.isProbeEnabled == false, "迁移到新环境仍禁用")
            t.equal(server.count, 0, "迁移不触发 provider 探测")
        }
        h.runSuite("ProbePolicy.crash recovery retains import opt out") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            try CCSwitchWriterTests.createSchema(env)
            let core = Core()
            let outcome = try core.add(raw: "\(server.base) sk-probe-orphan-protected gpt-probe-policy",
                                       ccOverride: true, grokOverride: false, cpaOverride: false,
                                       dshOverride: false, magpieOverride: false, allowProbes: false)
            t.expect(outcome.ok, "建立模拟崩溃前产物")
            // Delete only the temporary test ledger to simulate a crash between artifact and ledger writes.
            let ledger = URL(fileURLWithPath: env.dir + "/home/history.json")
            try Data(#"{"items":[]}"#.utf8).write(to: ledger, options: .atomic)
            t.equal(HistoryStore().snapshot().count, 0, "确认模拟账本确实为空")
            _ = core.reconcileWithCCSwitch()
            let adopted = core.history.snapshot().first { $0.ccProviderID == outcome.entry.ccProviderID }
            t.expect(adopted != nil, "恢复孤儿配置")
            t.expect(adopted?.id != outcome.entry.id, "确实从产物重建新条目")
            t.expect(adopted?.isProbeEnabled == false, "崩溃恢复不解除保护")
            t.equal(adopted?.healthAt, nil, "不凭配置存在虚构通过时间")
            t.equal(server.count, 0, "恢复也不发探测")
        }
        h.runSuite("ProbePolicy.stale metadata writer cannot reenable protection") { t in
            let env = try TestEnv(); defer { env.cleanup() }
            let server = try ProbePolicyServer()
            let core = Core()
            var entry = record("policy-stale-writer", server: server)
            try core.history.append(entry)
            _ = try core.setProbeEnabled(entryIDPrefix: entry.id, enabled: false)
            entry.note = "concurrent note"
            try core.history.update(entry)
            let saved = core.history.find(idPrefix: entry.id)!
            t.expect(!saved.isProbeEnabled, "旧写入不覆盖禁用状态")
            t.equal(saved.note, "concurrent note")
            t.equal(saved.availability, .probeDisabled)
        }
    }
}
