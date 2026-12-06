import Foundation
import KeyDropCore

private final class MonitoringHTTPServer {
    let listener: TCPServer
    let partial: Bool
    let cooldown: Bool
    let missingCatalog: Bool
    let catalogUnavailable: Bool
    let unavailableModels: Set<String>
    let chatEntered = DispatchSemaphore(value: 0)
    let releaseChat = DispatchSemaphore(value: 0)
    let stallChat: Bool
    private let lock = NSLock()
    private var requestedModels: [String] = []
    private var didStallChat = false
    func requestCount(for model: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requestedModels.filter { $0 == model }.count
    }
    var port: Int { listener.port }
    var base: String { "http://127.0.0.1:\(port)/v1" }
    static let models = ["gpt-monitor-ok", "gpt-monitor-denied", "gpt-monitor-failed"]

    init(partial: Bool = true, cooldown: Bool = false, missingCatalog: Bool = false, catalogUnavailable: Bool = false,
         unavailableModels: Set<String> = [], stallChat: Bool = false) throws {
        listener = try TCPServer()
        self.partial = partial
        self.cooldown = cooldown
        self.missingCatalog = missingCatalog
        self.catalogUnavailable = catalogUnavailable
        self.unavailableModels = unavailableModels
        self.stallChat = stallChat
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
        let first = request.components(separatedBy: "\r\n").first ?? ""
        var status = 404
        var body = #"{"error":{"message":"not found"}}"#
        if first.hasPrefix("GET "), first.contains("/models ") {
            status = catalogUnavailable ? 404 : 200
            let names = missingCatalog ? [] : Self.models
            body = String(data: try! JSONSerialization.data(withJSONObject: ["data": names.map { ["id": $0] }]), encoding: .utf8)!
        } else if first.hasPrefix("POST ") {
            var payload = request.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
            let header = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") } ?? ""
            let length = Int(header.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            if payload.utf8.count < length { payload += client.readBody(toLength: length - payload.utf8.count) }
            let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            let model = object?["model"] as? String
            if let model { lock.lock(); requestedModels.append(model); lock.unlock() }
            lock.lock()
            let shouldStall = stallChat && !didStallChat
            if shouldStall { didStallChat = true }
            lock.unlock()
            if shouldStall {
                chatEntered.signal()
                _ = releaseChat.wait(timeout: .now() + 10)
            }
            if let model, unavailableModels.contains(model) {
                status = 400
                body = #"{"error":{"message":"unknown provider for model"}}"#
            } else if partial, model == Self.models[0] || model == "gpt-monitor-new" || model == "test" {
                status = 200
                body = #"{"choices":[{"message":{"role":"assistant","content":"fixture ok"}}]}"#
            } else if partial, model == Self.models[1] {
                status = 403
                body = #"{"error":{"message":"model permission denied"}}"#
            } else if cooldown {
                status = 429
                body = #"{"error":{"message":"rate limited"}}"#
            } else {
                status = 503
                body = #"{"error":{"message":"upstream unavailable"}}"#
            }
        }
        let retry = status == 429 ? "Retry-After: 120\r\n" : ""
        client.write("HTTP/1.1 \(status) Fixture\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\(retry)Connection: close\r\n\r\n\(body)")
    }
}

enum MonitoringRegressionTests {
    private static func entry(_ id: String, server: MonitoringHTTPServer) -> HistoryEntry {
        var record = HistoryTests.entry(id, ts: 1)
        record.url = server.base
        record.models = MonitoringHTTPServer.models
        record.model = MonitoringHTTPServer.models[0]
        record.targets = []
        record.healthAt = 1
        record.modelProbeLog = Dictionary(uniqueKeysWithValues: MonitoringHTTPServer.models.map {
            ($0, [ProbePoint(t: 1, ms: 1, ok: true)])
        })
        return record
    }

    static func run(_ h: Harness) {
        h.runSuite("Monitoring.CPA unavailable config explains skipped probe") { t in
            let env = try TestEnv("monitor-cpa-unavailable-config")
            defer { env.cleanup() }
            setenv("KEYDROP_LLM_KEY", "", 1)
            let upstream = try MonitoringHTTPServer()
            let core = Core()
            var record = entry("cpa-unavailable-config", server: upstream)
            record.models = [MonitoringHTTPServer.models[0]]
            record.targets = ["cpa"]
            record.viaCPAOk = true
            record.viaCPAAt = 1
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "配置缺失时扫描仍正常完成")
            var saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.availability, .chainUnverified, "缺少链路证据保留待验证语义")
            t.expect(saved.viaCPAOk == nil && saved.viaCPAAt == nil, "跳过 CPA 不能继续显示旧成功")
            t.contains(saved.healthDetail ?? "", "CPA 链路未验证", "扫描说明本轮为什么没验证 CPA")
            t.contains(saved.healthDetail ?? "", "配置", "说明缺失的配置")
            _ = try core.refreshModels(entryIDPrefix: record.id, pickModels: { _ in record.models! })
            saved = core.history.find(idPrefix: record.id)!
            t.contains(saved.healthDetail ?? "", "CPA 链路未验证", "手动重测同样解释缺失证据")
            t.expect(saved.modelProbeLog?[record.model!]?.last?.cpa == nil, "不能伪造新的 CPA 成功或失败采样")
        }
        h.runSuite("Monitoring.CPA management failure stays explicit without file fallback") { t in
            let env = try TestEnv("monitor-cpa-management-failure")
            defer { env.cleanup(); Prefs.shared.resetForTest() }
            let upstream = try MonitoringHTTPServer()
            let management = try MonitoringHTTPServer()
            env.write("cpa-config.yaml", "port: 12345\napi-keys:\n  - sk-local-secret-fixture\n")
            setenv("KEYDROP_LLM_KEY", "", 1)
            Prefs.shared.cpaManagementKey = "management-secret-fixture"
            Prefs.shared.cpaAPIBase = "http://127.0.0.1:\(management.port)"
            let core = Core()
            var record = entry("cpa-management-failure", server: upstream)
            record.models = [MonitoringHTTPServer.models[0]]
            record.targets = ["cpa"]
            record.viaCPAOk = false
            record.viaCPAAt = 1
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "管理配置读取失败不阻塞上游验证")
            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.availability, .chainUnverified, "未测 CPA 不能沿用历史失败")
            t.equal(saved.upstreamModelStatus.passed, 1, "上游通过独立保留")
            t.contains(saved.healthDetail ?? "", "CPA 管理 API 返回 HTTP 404", "说明管理 API 的具体错误类别")
            t.expect(saved.viaCPAOk == nil && saved.viaCPAAt == nil, "没有本轮 CPA 结果时清除旧布尔状态")
            t.expect(saved.modelProbeLog?[record.model!]?.last?.cpa == nil, "API 模式失败不能偷偷改读本地有效配置")
            t.expect(!(saved.healthDetail ?? "").contains("secret-fixture"), "管理和客户端密钥不进入日志")
        }
        h.runSuite("Monitoring.manual probe drops stale credentials") { t in
            let env = try TestEnv("monitor-manual-probe-stale-key")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(stallChat: true)
            let core = Core()
            var record = entry("manual-probe-stale-key", server: server)
            record.health = "err"
            record.healthAt = 100
            record.healthDetail = "previous status"
            record.probeLog = [ProbePoint(t: 100, ms: 1, ok: false)]
            record.modelProbeLog = [record.model!: [ProbePoint(t: 100, ms: 1, ok: false)]]
            try core.history.append(record)

            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? core.testEntry(entryIDPrefix: record.id)
                completed.signal()
            }
            t.expect(server.chatEntered.wait(timeout: .now() + 5) == .success, "手动探测已进入模型请求")
            var edited = core.history.find(idPrefix: record.id)!
            edited.key = "sk-rotated-while-probing-222222"
            edited.raw = server.base + "\n" + edited.key!
            try core.history.update(edited)
            server.releaseChat.signal()
            t.expect(completed.wait(timeout: .now() + 10) == .success, "手动探测结束")

            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.key, "sk-rotated-while-probing-222222", "保留并发轮换后的 key")
            t.equal(saved.health, "err", "旧凭据成功结果不能标记新 key 可用")
            t.equal(saved.healthAt, 100, "过时结果不能推进健康时间")
            t.equal(saved.probeLog?.count, 1, "过时结果不能写 key 级监控点")
            t.equal(saved.modelProbeLog?[record.model!]?.count, 1, "过时结果不能写模型级监控点")
        }
        h.runSuite("Monitoring.refresh drops stale credentials") { t in
            let env = try TestEnv("monitor-refresh-stale-key")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(stallChat: true)
            let core = Core()
            var record = entry("refresh-stale-key", server: server)
            record.health = "err"
            record.healthAt = 100
            record.healthDetail = "previous status"
            record.probeLog = [ProbePoint(t: 100, ms: 1, ok: false)]
            record.modelProbeLog = [record.model!: [ProbePoint(t: 100, ms: 1, ok: false)]]
            try core.history.append(record)

            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? core.refreshModels(entryIDPrefix: record.id)
                completed.signal()
            }
            t.expect(server.chatEntered.wait(timeout: .now() + 5) == .success, "刷新探测已进入模型请求")
            var edited = core.history.find(idPrefix: record.id)!
            edited.key = "sk-rotated-during-refresh-333333"
            edited.raw = server.base + "\n" + edited.key!
            try core.history.update(edited)
            server.releaseChat.signal()
            t.expect(completed.wait(timeout: .now() + 15) == .success, "模型刷新结束")

            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.key, "sk-rotated-during-refresh-333333", "模型刷新不能覆盖并发轮换的 key")
            t.equal(saved.health, "err", "旧凭据结果不能标记新 key 可用")
            t.equal(saved.healthAt, 100, "旧刷新结果不能推进健康时间")
            t.equal(saved.probeLog?.count, 1, "旧刷新结果不能写 key 级监控点")
            t.equal(saved.modelProbeLog?[record.model!]?.count, 1, "旧刷新结果不能写模型级监控点")
        }
        h.runSuite("Monitoring.refresh preserves concurrent ledger edits") { t in
            let env = try TestEnv("monitor-refresh-preserves-edits")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(stallChat: true)
            let core = Core()
            let record = entry("refresh-preserve-edits", server: server)
            try core.history.append(record)

            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? core.refreshModels(entryIDPrefix: record.id)
                completed.signal()
            }
            t.expect(server.chatEntered.wait(timeout: .now() + 5) == .success, "刷新探测已进入模型请求")
            var edited = core.history.find(idPrefix: record.id)!
            edited.name = "concurrent rename"
            edited.note = "concurrent note"
            edited.targetSyncErrors = ["magpie": "pending repair"]
            try core.history.update(edited)
            server.releaseChat.signal()
            t.expect(completed.wait(timeout: .now() + 15) == .success, "模型刷新结束")

            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.name, "concurrent rename", "保留并发改名")
            t.equal(saved.note, "concurrent note", "保留并发备注")
            t.equal(saved.targetSyncErrors?["magpie"], "pending repair", "保留并发同步错误")
        }
        h.runSuite("Monitoring.slow older probe cannot replace newer result") { t in
            let env = try TestEnv("monitor-probe-order")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(stallChat: true)
            let core = Core()
            var record = entry("probe-order", server: server)
            record.health = "err"
            record.healthAt = 1
            try core.history.append(record)

            let olderCompleted = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? core.testEntry(entryIDPrefix: record.id)
                olderCompleted.signal()
            }
            t.expect(server.chatEntered.wait(timeout: .now() + 5) == .success, "较早探测已停在网络响应前")

            let newerCompleted = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = try? core.testEntry(entryIDPrefix: record.id)
                newerCompleted.signal()
            }
            t.expect(newerCompleted.wait(timeout: .now() + 10) == .success, "较新探测先完成")
            let newer = core.history.find(idPrefix: record.id)!
            t.expect((newer.healthAt ?? 0) > 1, "较新结果已写入")

            server.releaseChat.signal()
            t.expect(olderCompleted.wait(timeout: .now() + 10) == .success, "较早探测随后完成")
            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.healthAt, newer.healthAt, "晚到的旧请求不能覆盖较新健康时间")
            t.equal(saved.probeLog?.count, newer.probeLog?.count, "旧请求不追加监控点")
        }
        h.runSuite("Monitoring.edit recovers failed status and verifies CPA") { t in
            let env = try TestEnv("monitor-edit-recovery")
            defer { env.cleanup() }
            let upstream = try MonitoringHTTPServer()
            let cpa = try MonitoringHTTPServer()
            env.write("cpa-config.yaml", "port: \(cpa.port)\napi-keys:\n  - sk-cpa-fixture\n")
            setenv("KEYDROP_LLM_KEY", "sk-cpa-fixture", 1)
            defer { unsetenv("KEYDROP_LLM_KEY") }
            Prefs.shared.cpaResident = false
            let core = Core()
            let imported = try core.add(raw: upstream.base + "\nsk-edit-health-fixture1111", ccOverride: false,
                                        grokOverride: false, cpaOverride: true, dshOverride: false,
                                        models: [MonitoringHTTPServer.models[0]], force: true).entry
            var failed = core.history.find(idPrefix: imported.id)!
            failed.health = "err"
            failed.failStreak = 3
            failed.viaCPAOk = false
            failed.viaCPAAt = 1
            try core.history.update(failed)
            _ = try core.editEntry(entryIDPrefix: failed.id, models: ["gpt-monitor-new"])
            let saved = core.history.find(idPrefix: failed.id)!
            t.equal(saved.availability, .available, "编辑选中成功模型后应解除旧失败状态")
            t.equal(saved.modelProbeLog?["gpt-monitor-new"]?.last?.cpa, true, "编辑完成同步后验证 CPA")
            t.expect(saved.failStreak == nil && saved.viaCPAOk == true, "清理旧重试和 CPA 失败状态")
        }
        h.runSuite("Monitoring.CPA probes every successful selected model") { t in
            let env = try TestEnv("monitor-cpa-secondary-route")
            defer { env.cleanup() }
            let upstream = try MonitoringHTTPServer()
            let cpa = try MonitoringHTTPServer(unavailableModels: ["gpt-monitor-new"])
            env.write("cpa-config.yaml", "port: \(cpa.port)\napi-keys:\n  - sk-cpa-fixture\n")
            setenv("KEYDROP_LLM_KEY", "sk-cpa-fixture", 1)
            defer { unsetenv("KEYDROP_LLM_KEY") }
            let core = Core()
            var record = entry("cpa-secondary-route", server: upstream)
            record.models = [MonitoringHTTPServer.models[0], "gpt-monitor-new"]
            record.targets = ["cpa"]
            record.modelProbeLog = nil
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "多模型 CPA 扫描完成")
            var saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.modelProbeLog?["gpt-monitor-new"]?.last?.cpa, false, "非默认模型缺少 CPA 路由必须记录失败")
            t.expect(!HistorySections([saved]).attention.isEmpty && !saved.healthColor.ok, "默认模型通过不能掩盖其他 CPA 模型失败")
            t.equal(saved.modelStatus.failed, 1, "模型计数包含真实 CPA 失败")
            _ = try core.refreshModels(entryIDPrefix: record.id, pickModels: { _ in record.models! })
            saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.probeLog?.last?.cpa, false, "手动重测聚合状态也包含非默认 CPA 失败")
            t.expect(cpa.requestCount(for: "gpt-monitor-new") >= 2, "自动和手动路径均实际请求非默认模型")
        }
        h.runSuite("Monitoring.missing catalog still probes configured models") { t in
            let env = try TestEnv("monitor-no-catalog-endpoint")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(catalogUnavailable: true)
            let result = APITester.test(url: server.base, key: "sk-no-catalog-fixture",
                                       preferredModel: "gpt-monitor-new", probePool: ["gpt-monitor-new"])
            t.expect(result.ok, "没有 models 接口仍能调用已配置模型")
            t.equal(result.modelProbePoints(at: 1)["gpt-monitor-new"]?.ok, true, "实际模型有采样，不借用占位模型的结果")
            t.expect(server.requestCount(for: "test") == 0, "已配置模型不探测占位 test")
        }
        h.runSuite("Monitoring.CPA shared gateway retains sibling model routes") { t in
            let env = try TestEnv("monitor-cpa-shared-models")
            defer { env.cleanup() }
            env.write("cpa-config.yaml", "port: 8317\n")
            Prefs.shared.cpaResident = false
            let server = try MonitoringHTTPServer()
            let core = Core()
            let first = try core.add(raw: server.base + "\nsk-shared-first111111", ccOverride: false,
                                     grokOverride: false, cpaOverride: true, dshOverride: false,
                                     models: [MonitoringHTTPServer.models[0]], force: true).entry
            let second = try core.add(raw: server.base + "\nsk-shared-second222222", ccOverride: false,
                                      grokOverride: false, cpaOverride: true, dshOverride: false,
                                      models: ["gpt-monitor-new"], force: true).entry
            let writer = CPAWriter(configPath: env.dir + "/cpa-config.yaml")
            t.equal(Set(writer.entryModels(baseURL: server.base)), Set([MonitoringHTTPServer.models[0], "gpt-monitor-new"]),
                    "第二个条目选中的模型必须实际进入 CPA 路由")
            _ = try core.editEntry(entryIDPrefix: first.id, models: ["gpt-edited-model"], verify: false)
            t.equal(Set(writer.entryModels(baseURL: server.base)), Set(["gpt-edited-model", "gpt-monitor-new"]),
                    "编辑一条记录不能移除同上游其他条目的模型")
            _ = try core.refreshModels(entryIDPrefix: second.id, pickModels: { _ in [MonitoringHTTPServer.models[0]] })
            t.equal(Set(writer.entryModels(baseURL: server.base)), Set(["gpt-edited-model", MonitoringHTTPServer.models[0]]),
                    "刷新改选只替换本条目的模型，保留同组其他选择")
        }
        h.runSuite("Monitoring.proxy and manual refresh recover CPA status") { t in
            let env = try TestEnv("monitor-cpa-recovery")
            defer { env.cleanup() }
            let upstream = try MonitoringHTTPServer()
            let cpa = try MonitoringHTTPServer()
            env.write("cpa-config.yaml", "port: \(cpa.port)\napi-keys:\n  - sk-cpa-fixture\n")
            setenv("KEYDROP_LLM_KEY", "sk-cpa-fixture", 1)
            defer { unsetenv("KEYDROP_LLM_KEY") }
            let core = Core()
            Prefs.shared.proxy = "http://127.0.0.1:\(upstream.port)"
            var record = entry("cpa-proxy-recovery", server: upstream)
            record.url = "http://127.0.0.1:1/v1"
            record.health = "proxy-ok"
            record.models = [MonitoringHTTPServer.models[0]]
            record.targets = ["cpa"]
            record.viaCPAOk = false
            record.viaCPAAt = 1
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "经代理扫描完成")
            var saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.health, "proxy-ok", "确实走代理路径")
            t.equal(saved.viaCPAOk, true, "经代理的可用上游也重新验证 CPA")
            t.equal(saved.modelProbeLog?[record.model!]?.last?.cpa, true, "模型采样记录本次 CPA 成功")
            saved.viaCPAOk = false
            saved.viaCPAAt = 1
            try core.history.update(saved)
            _ = try core.refreshModels(entryIDPrefix: record.id, pickModels: { _ in record.models! })
            saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.viaCPAOk, true, "手动刷新也能解除旧 CPA 失败")
            t.equal(saved.probeLog?.last?.cpa, true, "刷新监控保存实际链路结果")
        }
        h.runSuite("Monitoring.explicit invalid responses record failures") { t in
            let env = try TestEnv("monitor-invalid-body")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .catalogOnly)
            let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1", key: "sk-invalid-body-fixture",
                                        preferredModel: "gpt-5.6-sol", probePool: ["gpt-5.6-sol"])
            t.expect(!result.reachabilityOnly && !result.ok, "实际请求返回目录 JSON 应为模型失败")
            t.equal(result.modelProbePoints(at: 1)["gpt-5.6-sol"]?.ok, false, "已请求模型的无效响应应留下失败采样")
        }
        h.runSuite("Monitoring.scan only records actually requested models") { t in
            let env = try TestEnv("monitor-no-invented-scan")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(partial: false)
            let core = Core()
            var record = entry("no-invented-scan", server: server)
            record.models = (1...6).map { "gpt-sample-\($0)" }
            record.model = record.models?.first
            record.modelProbeLog = nil
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "扫描完成")
            let saved = core.history.find(idPrefix: record.id)!
            for model in record.models! {
                t.equal(saved.modelProbeLog?[model]?.isEmpty == false, server.requestCount(for: model) > 0,
                        "\(model) 未请求时不能伪造失败采样")
            }
        }
        h.runSuite("Monitoring.refresh only records actually requested models") { t in
            let env = try TestEnv("monitor-no-invented-refresh")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(partial: false)
            let core = Core()
            var record = entry("no-invented-refresh", server: server)
            record.models = (1...6).map { "gpt-sample-\($0)" }
            record.model = record.models?.first
            record.modelProbeLog = nil
            try core.history.append(record)
            _ = try? core.refreshModels(entryIDPrefix: record.id)
            let saved = core.history.find(idPrefix: record.id)!
            for model in record.models! {
                t.equal(saved.modelProbeLog?[model]?.isEmpty == false, server.requestCount(for: model) > 0,
                        "\(model) 刷新未请求时不能伪造失败采样")
            }
        }
        h.runSuite("Monitoring.partial scan replaces stale green model points") { t in
            let env = try TestEnv("monitor-partial-scan")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer()
            let core = Core()
            let record = entry("monitor-partial-scan", server: server)
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "扫描完成")
            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.health, "ok", "局部模型失败不改变仍可用的 provider")
            t.equal(saved.modelProbeLog?[MonitoringHTTPServer.models[0]]?.last?.ok, true, "成功模型仍是绿色")
            for model in MonitoringHTTPServer.models.dropFirst() {
                t.equal(saved.modelProbeLog?[model]?.last?.ok, false, "\(model) 的明确失败不保留旧绿")
                t.equal(saved.modelProbeLog?[model]?.count, 2, "\(model) 新增真实探测点")
            }
        }
        h.runSuite("Monitoring.refresh failure records key and model timeline") { t in
            let env = try TestEnv("monitor-refresh-failure")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(partial: false)
            let core = Core()
            let record = entry("monitor-refresh-failure", server: server)
            try core.history.append(record)
            do {
                _ = try core.refreshModels(entryIDPrefix: record.id)
                t.expect(false, "明确服务失败时重测报告失败")
            } catch { t.expect(true, "重测返回失败") }
            let saved = core.history.find(idPrefix: record.id)!
            t.expect((saved.healthAt ?? 0) > 1, "重测确实更新了健康时间")
            t.equal(saved.probeLog?.last?.ok, false, "失败重测写入 key 监控点")
            for model in MonitoringHTTPServer.models {
                t.equal(saved.modelProbeLog?[model]?.last?.ok, false, "失败重测更新 \(model) 的监控点")
            }
        }
        h.runSuite("Monitoring.reconciliation preserves complete CPA evidence") { t in
            let env = try TestEnv("monitor-cpa-reconciliation")
            defer { env.cleanup() }
            try CCSwitchWriterTests.createSchema(env)
            let upstream = try MonitoringHTTPServer()
            let cpa = try MonitoringHTTPServer()
            env.write("cpa-config.yaml", "port: \(cpa.port)\napi-keys:\n  - sk-cpa-reconciliation-fixture\n")
            let core = Core()
            var record = entry("cpa-reconciliation", server: upstream)
            record.models = [MonitoringHTTPServer.models[0]]
            record.targets = ["ccswitch-codex", "cpa"]
            record.ccProviderID = "fixture-provider-not-present"
            record.healthAt = Date().timeIntervalSince1970
            record.modelProbeLog = nil
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 3600) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "对账完成，定时扫描因新鲜度跳过")
            let saved = core.history.find(idPrefix: record.id)!
            t.expect(saved.ccMissing == true, "确实经过 cc 对账")
            t.equal(saved.modelProbeLog?[record.model!]?.last?.cpa, true, "对账新采样同样验证 CPA")
            t.equal(saved.probeLog?.last?.cpa, true, "key 级新采样记录同一次链路结果")
            t.equal(saved.currentCPAResult, true, "对账不会用上游采样抹掉完整链路状态")
            t.expect(cpa.requestCount(for: record.model!) > 0, "确实请求 CPA，不能复制旧成功")
        }
        h.runSuite("Monitoring.reconciliation records model timeline before stale scan skips") { t in
            let env = try TestEnv("monitor-reconciliation")
            defer { env.cleanup() }
            try CCSwitchWriterTests.createSchema(env)
            let server = try MonitoringHTTPServer()
            let core = Core()
            var record = entry("monitor-reconciliation", server: server)
            record.targets = ["ccswitch-codex"]
            record.ccProviderID = "fixture-provider-not-present"
            record.modelProbeLog = nil
            record.healthAt = Date().timeIntervalSince1970
            try core.history.append(record)
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 3600) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 20) == .success, "对账和扫描完成")
            let saved = core.history.find(idPrefix: record.id)!
            t.expect(saved.ccMissing == true, "确实经过 cc 对账")
            t.equal(saved.probeLog?.last?.ok, true, "对账 key 监控点存在")
            t.equal(saved.modelProbeLog?[MonitoringHTTPServer.models[0]]?.last?.ok, true, "对账成功模型写入首个监控点")
            for model in MonitoringHTTPServer.models.dropFirst() {
                t.equal(saved.modelProbeLog?[model]?.last?.ok, false, "对账失败模型写入首个监控点")
            }
        }
        h.runSuite("Monitoring.partial import records rejected model probes") { t in
            let env = try TestEnv("monitor-partial-import")
            defer { env.cleanup() }
            env.write("cpa-config.yaml", "port: 8317\n")
            Prefs.shared.cpaResident = false
            let server = try MonitoringHTTPServer()
            let core = Core()
            let result = try core.add(raw: "\(server.base)\nsk-monitor-import-fixture1111", ccOverride: false,
                                      grokOverride: false, cpaOverride: true, dshOverride: false,
                                      models: nil, force: false)
            let saved = core.history.find(idPrefix: result.entry.id)!
            t.equal(saved.modelProbeLog?[MonitoringHTTPServer.models[0]]?.last?.ok, true, "导入保留实际成功模型的监控点")
            for model in MonitoringHTTPServer.models.dropFirst() {
                t.equal(saved.modelProbeLog?[model]?.last?.ok, false, "导入不遗漏明确拒绝的模型")
            }
        }
        h.runSuite("Monitoring.proxy preserves individual model outcomes") { t in
            let env = try TestEnv("monitor-proxy")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer()
            let result = APITester.test(url: "http://127.0.0.1:1/v1", key: "sk-monitor-proxy-fixture",
                                        timeout: 2, proxy: "http://127.0.0.1:\(server.port)",
                                        probePool: MonitoringHTTPServer.models, knownNeedsProxy: true)
            t.expect(result.ok && result.needsProxy, "代理部分成功仍可用")
            t.equal(Set(result.failedModels), Set(MonitoringHTTPServer.models.dropFirst()), "代理不丢失拒绝和服务失败")
            let points = result.modelProbePoints(at: 12)
            t.equal(points[MonitoringHTTPServer.models[0]]?.ok, true, "代理成功模型为绿")
            t.equal(points[MonitoringHTTPServer.models[1]]?.ok, false, "代理拒绝模型为红")
            t.equal(points[MonitoringHTTPServer.models[2]]?.ok, false, "代理服务失败模型为红")
        }
        h.runSuite("Monitoring.missing catalog uses explicit preferred model without pool") { t in
            for unavailable in [false, true] {
                for model in MonitoringHTTPServer.models.prefix(2) {
                    let server = try MonitoringHTTPServer(missingCatalog: true, catalogUnavailable: unavailable)
                    let result = APITester.test(url: server.base, key: "sk-monitor-preferred-no-catalog", timeout: 2,
                                                preferredModel: model)
                    t.expect(server.requestCount(for: model) > 0, "空目录或 404 仍请求显式模型")
                    t.equal(server.requestCount(for: "test"), 0, "不得用占位模型代替显式模型")
                    t.equal(result.models, [], "不把配置模型冒充服务目录")
                    if model == MonitoringHTTPServer.models[0] {
                        t.equal(result.workingModels, [model], "保留真实模型成功证据")
                    } else {
                        t.expect(!result.ok && result.authFailed, "显式模型被拒绝不能借用占位模型通过")
                        t.equal(result.failedModels, [model], "保留真实模型失败证据")
                    }
                }
            }
        }
        h.runSuite("Monitoring.empty catalog preserves explicit model identities") { t in
            let env = try TestEnv("monitor-empty-catalog")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(missingCatalog: true)
            let result = APITester.test(url: server.base, key: "sk-monitor-empty-fixture", timeout: 2,
                                        probePool: MonitoringHTTPServer.models)
            t.expect(result.ok, "空目录不阻止已配置模型实测")
            t.equal(result.models, [], "服务目录保持为空")
            t.equal(result.workingModels, [MonitoringHTTPServer.models[0]], "配置模型的成功结果保留")
            t.equal(Set(result.failedModels), Set(MonitoringHTTPServer.models.dropFirst()), "配置模型的失败结果保留")
            t.equal(result.modelProbePoints(at: 13).count, 3, "空目录仍有三个真实模型监控点")
            let synthetic = APITester.test(url: server.base, key: "sk-monitor-placeholder-fixture", timeout: 2)
            t.expect(synthetic.ok, "占位请求本身通过")
            t.equal(synthetic.workingModels, [], "占位 test 不作为真实模型")
            t.equal(synthetic.modelProbePoints(at: 14), [:], "占位 test 不进入模型监控")
        }
        h.runSuite("Monitoring.configured probe does not pollute remote catalog") { t in
            let env = try TestEnv("monitor-catalog-identity")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer()
            let result = APITester.test(url: server.base, key: "sk-monitor-catalog-fixture", timeout: 2,
                                        probePool: ["gpt-monitor-new"])
            t.equal(result.workingModels, ["gpt-monitor-new"], "目录外手填模型有实际结果")
            t.equal(result.models, MonitoringHTTPServer.models, "远端目录不混入配置模型")
            t.equal(result.modelProbePoints(at: 15)["gpt-monitor-new"]?.ok, true, "目录外配置模型有监控点")
        }
        h.runSuite("Monitoring.refresh probes newly selected model") { t in
            let env = try TestEnv("monitor-refresh-selection")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer()
            let core = Core()
            var record = entry("monitor-refresh-selection", server: server)
            record.models = [MonitoringHTTPServer.models[0]]
            try core.history.append(record)
            let message = try core.refreshModels(entryIDPrefix: record.id, pickModels: { _ in ["gpt-monitor-new"] })
            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.model, "gpt-monitor-new", "改选写入当前模型")
            t.expect(server.requestCount(for: "gpt-monitor-new") > 0, "实际请求了新模型")
            t.equal(saved.modelProbeLog?["gpt-monitor-new"]?.last?.ok, true, "新模型写入成功监控点")
            t.equal(saved.health, "ok", "新模型成功维持可用")
            t.contains(message, "改选", "返回新选择的验证结果")
        }
        h.runSuite("Monitoring.refresh selected failure cannot borrow catalog success") { t in
            let env = try TestEnv("monitor-refresh-selection-fail")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer()
            let core = Core()
            var record = entry("monitor-refresh-selection-fail", server: server)
            record.models = [MonitoringHTTPServer.models[0]]
            try core.history.append(record)
            let message = try core.refreshModels(entryIDPrefix: record.id, pickModels: { _ in ["gpt-monitor-new-failed"] })
            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.model, "gpt-monitor-new-failed", "失败也保留用户选择")
            t.expect(server.requestCount(for: "gpt-monitor-new-failed") > 0, "实际请求了新模型")
            t.equal(saved.modelProbeLog?["gpt-monitor-new-failed"]?.last?.ok, false, "新模型失败写入红点")
            t.expect(saved.health != "ok", "目录中旧模型可用不能让新选择变绿")
            t.expect(!message.hasPrefix("✓ 可用"), "刷新结果不再声称新选择可用")
            t.equal(saved.probeLog?.last?.ok, false, "key 最近监控点对应新模型失败")
        }
        h.runSuite("Monitoring.refresh empty catalog probes configured model") { t in
            let env = try TestEnv("monitor-refresh-empty-catalog")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(missingCatalog: true)
            let core = Core()
            var record = entry("monitor-refresh-empty-catalog", server: server)
            record.models = [MonitoringHTTPServer.models[0]]
            try core.history.append(record)
            _ = try core.refreshModels(entryIDPrefix: record.id)
            let saved = core.history.find(idPrefix: record.id)!
            t.equal(saved.models, [MonitoringHTTPServer.models[0]], "空目录保留配置")
            t.expect(server.requestCount(for: MonitoringHTTPServer.models[0]) > 0, "空目录探测实际配置模型")
            t.equal(server.requestCount(for: "test"), 0, "配置已知时不使用占位模型")
            t.equal(saved.modelProbeLog?[MonitoringHTTPServer.models[0]]?.count, 2, "空目录刷新增加真实模型记录")
        }
        h.runSuite("Monitoring.reconciliation probes explicit models outside catalog") { t in
            let env = try TestEnv("monitor-reconcile-explicit-model")
            defer { env.cleanup() }
            try CCSwitchWriterTests.createSchema(env)
            let server = try MonitoringHTTPServer(missingCatalog: true)
            let core = Core()
            var record = entry("monitor-reconcile-explicit-model", server: server)
            record.models = ["gpt-monitor-new"]
            record.model = "gpt-monitor-new"
            record.modelProbeLog = nil
            record.targets = ["ccswitch-codex"]
            record.ccProviderID = record.id
            try core.history.append(record)
            _ = core.reconcileWithCCSwitch()
            let saved = core.history.find(idPrefix: record.id)!
            t.expect(server.requestCount(for: "gpt-monitor-new") > 0, "对账实测已配置模型")
            t.equal(saved.modelProbeLog?["gpt-monitor-new"]?.last?.ok, true, "对账为目录外配置模型保存监控")
        }
        h.runSuite("Monitoring.pinned model outside pool preserves actual result") { t in
            let env = try TestEnv("monitor-pinned-model")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer()
            let result = APITester.test(url: server.base, key: "sk-monitor-pinned-fixture", timeout: 2,
                                       preferredModel: "gpt-monitor-new", probePool: [MonitoringHTTPServer.models[0]])
            t.expect(server.requestCount(for: "gpt-monitor-new") > 0, "首选模型实际已测试")
            t.equal(result.modelProbePoints(at: 20)["gpt-monitor-new"]?.ok, true, "首选模型不在目录/列表时也保存实测结果")
        }
        h.runSuite("Monitoring.cooldown skips do not create probe points") { t in
            let env = try TestEnv("monitor-cooldown")
            defer { env.cleanup() }
            let server = try MonitoringHTTPServer(partial: false, cooldown: true)
            let core = Core()
            let record = entry("monitor-cooldown", server: server)
            try core.history.append(record)
            do { _ = try core.refreshModels(entryIDPrefix: record.id) } catch {}
            let before = core.history.find(idPrefix: record.id)!
            do { _ = try core.refreshModels(entryIDPrefix: record.id) }
            catch { t.expect(true, "冷却中提前返回") }
            let after = core.history.find(idPrefix: record.id)!
            t.equal(after.healthAt, before.healthAt, "冷却不刷新探测时间")
            t.equal(after.probeLog, before.probeLog, "冷却不增加 key 探测点")
            t.equal(after.modelProbeLog, before.modelProbeLog, "冷却不增加模型探测点")
        }
    }
}
