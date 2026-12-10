import Foundation
import KeyDropCore

/// 导入管线端到端测试 —— 产品核心:粘贴内容 → 解析 → 路由 → 写入正确目标、正确字段。
/// 每个用例都验证「DB 行(app_type/endpoint/settings_config)+ 真实配置文件内容 + entry 元数据」三层落点。
enum ImportPipelineTests {

    /// 建库 + 建 Core;返回 (env, core, db 路径)
    private static func makeEnv(_ name: String) -> (TestEnv, Core) {
        let env = try! TestEnv(name)
        try! CCSwitchWriterTests.createSchema(env)
        return (env, Core())
    }

    private static func db(_ env: TestEnv) -> DB { try! DB(path: env.dir + "/cc-switch.db") }

    private final class LockedImportResult: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var cancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return value
        }
        func set(cancelled: Bool) {
            lock.lock(); defer { lock.unlock() }
            value = cancelled
        }
    }

    static func run(_ h: Harness) {

        h.runSuite("导入管线.专用模态模型保留并跳过文本验证") { t in
            let (env, core) = makeEnv("pipe-modalities")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .modalityCatalog)
            let url = "http://127.0.0.1:\(server.port)/v1"
            let selected = ["Xing-Video2.1", "xing-audio3.0", "xing-image2.0", "stepaudio-2.5-tts", "xing4.1-preview", "xing-vl2.0"]
            let result = try core.add(raw: "\(url)\nsk-modality-import-fixture", ccOverride: true,
                                      grokOverride: false, cpaOverride: false, dshOverride: false,
                                      magpieOverride: false) { _ in selected }
            t.expect(result.ok, "混合模态正常导入")
            t.equal(result.entry.configuredModels, selected, "保留所有选中的模型及原始 ID")
            t.equal(Set(server.chatModelsRequested()), Set(["xing4.1-preview", "xing-vl2.0"]),
                    "导入仅验证文本与视觉对话模型")
            t.contains(result.lines.joined(separator: "\n"), "需对应接口验证", "明确说明专用模型尚未验证")
            var saved = core.history.find(idPrefix: result.entry.id)!
            t.equal(Set(saved.modelProbeLog?.keys.map { $0 } ?? []), Set(["xing4.1-preview", "xing-vl2.0"]),
                    "未发送的专用模型没有红点或绿点")
            let config = try JSONSerialization.jsonObject(with: Data(env.read("opencode.json").utf8)) as! [String: Any]
            let active = config["model"] as? String ?? ""
            t.expect(active.hasSuffix("/xing4.1-preview"), "默认对话模型不落在排在首位的视频模型上")
            let beforeEdit = server.chatModelsRequested().count
            _ = try core.editEntry(entryIDPrefix: saved.id, models: selected)
            let editedRequests = Array(server.chatModelsRequested().dropFirst(beforeEdit))
            t.equal(Set(editedRequests), Set(["xing4.1-preview", "xing-vl2.0"]), "编辑验证同样跳过专用模型")
            _ = try core.refreshModels(entryIDPrefix: saved.id) { _ in selected }
            let done = DispatchSemaphore(value: 0)
            core.scanHealth(staleAfter: 0) { _ in done.signal() }
            t.expect(done.wait(timeout: .now() + 10) == .success, "监控正常结束")
            t.expect(server.chatModelsRequested().allSatisfy { ["xing4.1-preview", "xing-vl2.0"].contains($0) },
                     "刷新和监控不会再次发送专用模型的文本请求")
            saved = core.history.find(idPrefix: saved.id)!
            t.equal(saved.configuredModels, selected, "重测后仍保留完整模型列表")
            t.expect(selected.prefix(4).allSatisfy { saved.modelProbeLog?[$0] == nil }, "专用模型保持待对应接口验证")
        }

        h.runSuite("导入管线.只导入专用模态不冒充文本可用") { t in
            let (env, core) = makeEnv("pipe-media-only")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .modalityCatalog)
            let models = ["Xing-Video2.1", "xing-audio3.0", "xing-image2.0"]
            let result = try core.add(raw: "http://127.0.0.1:\(server.port)/v1\nsk-media-import-fixture",
                                      ccOverride: true, grokOverride: false, cpaOverride: false,
                                      dshOverride: false, magpieOverride: false, models: models)
            t.expect(result.ok, "有模型目录时可保留专用模型的配置")
            t.equal(result.entry.configuredModels, models, "不丢弃专用模型")
            t.expect(server.chatModelsRequested().isEmpty, "显式专用模型不触发站点其他模型的探测")
            let saved = core.history.find(idPrefix: result.entry.id)!
            t.expect(!saved.healthColor.ok && saved.modelProbeLog?.isEmpty != false, "没有实际模态验证就不显示通过")
        }

        h.runSuite("导入管线.specialized invalid catalog 不写入或保留成功状态") { t in
            let (env, core) = makeEnv("pipe-invalid-media-catalog")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .notFound, catalogResponses: [
                "/v1/models": #"{"error":{"message":"upstream failed"}}"#
            ])
            let raw = "http://127.0.0.1:\(server.port)/v1\nsk-invalid-media-catalog-fixture"
            let models = ["Xing-Video2.1", "xing-audio3.0"]
            let historyIDs = core.history.snapshot().map(\.id)
            do {
                _ = try core.add(raw: raw, ccOverride: true, grokOverride: false, cpaOverride: false,
                                 dshOverride: false, magpieOverride: false, models: models)
                t.expect(false, "错误目录响应不能通过默认导入验证")
            } catch {
                t.contains(error.localizedDescription, "模型目录", "导入失败说明目录问题")
            }
            t.expect(core.history.snapshot().map(\.id) == historyIDs && !env.fileExists("home/history.json"),
                     "失败验证不新增账本记录或生成账本文件")
            t.equal(try db(env).scalar("SELECT count(*) FROM providers"), "0", "失败验证不写入 cc-switch")
            t.expect(!env.fileExists("opencode.json"), "失败验证不写入 OpenCode")

            let imported = try core.add(raw: raw, ccOverride: true, grokOverride: false, cpaOverride: false,
                                        dshOverride: false, magpieOverride: false, models: models, force: true)
            t.expect(imported.ok, "显式跳过验证仍可保留配置")
            do {
                _ = try core.refreshModels(entryIDPrefix: imported.entry.id)
                t.expect(false, "手动重测不能把错误目录标为网关可达")
            } catch {
                t.contains(error.localizedDescription, "模型目录", "重测保留真实失败原因")
            }
            let saved = core.history.find(idPrefix: imported.entry.id)!
            t.equal(saved.configuredModels, models, "重测失败不丢失已配置的专用模型")
            t.expect(!saved.healthColor.ok && saved.health != "reachable", "错误目录不留下成功或网关可达状态")
            t.expect(saved.modelProbeLog?.isEmpty != false, "未发送专用请求不制造模型红点")
            t.equal(server.countRequests("/v1/chat/completions") + server.countRequests("/v1/messages") + server.countRequests("/v1/responses"), 0,
                    "导入和重测都不对专用模型发送文本请求")
        }

        h.runSuite("导入管线.编辑专用模型不伪造可达状态") { t in
            let (env, core) = makeEnv("pipe-media-edit")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .modalityCatalog)
            for verify in [true, false] {
                let imported = try core.add(raw: "http://127.0.0.1:\(server.port)/v1\nsk-media-edit-\(verify)-fixture",
                                             ccOverride: true, grokOverride: false, cpaOverride: false,
                                             dshOverride: false, magpieOverride: false,
                                             models: ["xing4.1-preview"], force: true)
                guard imported.ok, var entry = core.history.find(idPrefix: imported.entry.id) else {
                    t.expect(false, "编辑前导入必须成功: " + imported.lines.joined(separator: " | "))
                    continue
                }
                entry.health = "dead"
                entry.healthDetail = "HTTP 401（认证失败）"
                entry.healthAt = 1
                try core.history.update(entry)
                let requestsBeforeEdit = server.totalRequestCount
                let detail = try core.editEntry(entryIDPrefix: entry.id, models: ["Xing-Video2.1"], verify: verify)
                let saved = core.history.find(idPrefix: entry.id)!
                t.equal(saved.configuredModels, ["Xing-Video2.1"], "专用模型配置仍正常保存")
                t.equal(server.totalRequestCount, requestsBeforeEdit, "编辑专用模型不执行文本验证")
                t.equal(saved.health, "dead", "没有实际请求不能把认证失败改成网关可达")
                t.equal(saved.healthAt, 1, "未探测不能更新时间戳")
                t.contains(detail, "需对应接口验证", "提示专用模型尚未验证")
            }
        }

        h.runSuite("导入管线.取消慢请求") { t in
            for multi in [false, true] {
                let (env, core) = makeEnv("pipe-cancel-network-\(multi)")
                defer { env.cleanup() }
                let server = try MockHTTPServer(mode: .stalledImportProbe)
                defer { for _ in 0..<4 { server.releaseImportProbe.signal() } }
                env.write("cpa-config.yaml", "port: 8317\n")
                let original = env.read("cpa-config.yaml")
                let historyIDs = core.history.snapshot().map(\.id)
                let url = "http://127.0.0.1:\(server.port)/v1"
                let keys = "sk-fixturecancel111111" + (multi ? "\nsk-fixturecancel222222" : "")
                let operation = ImportOperation()
                let done = DispatchGroup()
                done.enter()
                let result = LockedImportResult()
                DispatchQueue.global().async {
                    defer { done.leave() }
                    do {
                        _ = try core.add(raw: "\(url)\n\(keys)", ccOverride: !multi, grokOverride: false,
                                         cpaOverride: multi, dshOverride: false, operation: operation)
                        result.set(cancelled: false)
                    } catch {
                        result.set(cancelled: error is CancellationError)
                    }
                }
                t.expect(server.importProbeStarted.wait(timeout: .now() + 4) == .success, "取消前真实请求已发出")
                t.expect(operation.cancel(), "写入前允许取消")
                let finished = done.wait(timeout: .now() + 2)
                t.expect(finished == .success, "不等模拟服务释放就结束")
                if finished == .timedOut {
                    for _ in 0..<4 { server.releaseImportProbe.signal() }
                    done.wait()
                }
                t.expect(result.cancelled, "网络取消返回明确结果")
                t.expect(core.history.snapshot().map(\.id) == historyIDs && !env.fileExists("home/history.json"),
                         "取消后内存账本没有新增记录，磁盘没有生成账本")
                t.equal(env.read("cpa-config.yaml"), original, "取消后配置未改动")
                t.equal(try db(env).scalar("SELECT count(*) FROM providers"), "0", "未写入 cc-switch")
            }
        }

        h.runSuite("导入管线.阶段与写入边界") { t in
            let (env, core) = makeEnv("pipe-import-stages")
            defer { env.cleanup() }
            let server = try MockHTTPServer()
            var stages: [ImportOperation.Stage] = []
            var operation: ImportOperation?
            var refusedDuringWrite = false
            let token = ImportOperation { stage in
                stages.append(stage)
                if stage == .writing { refusedDuringWrite = operation?.cancel() == false }
            }
            operation = token
            defer { operation = nil }
            let result = try core.add(raw: "http://127.0.0.1:\(server.port)/v1\nsk-stages111111111",
                                      ccOverride: true, grokOverride: false, cpaOverride: false,
                                      dshOverride: false, operation: token) { options in
                Array(options.prefix(1))
            }
            t.expect(result.ok && refusedDuringWrite, "进入写入后取消不打断配置")
            t.equal(stages, [.parsing, .verifying, .choosingModels, .verifying, .writing], "阶段按实际顺序显示")
            t.expect(core.history.find(idPrefix: result.entry.id) != nil, "写入阶段完成账本")
        }
        h.runSuite("导入管线.DSH 专用") { t in
            let (env, core) = makeEnv("pipe-dsh-only")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .notFound)
            let url = "http://127.0.0.1:\(server.port)/v1"
            let model = "example/deepseek-v4.1-flash"
            let key = "sk-fixture-dsh-only-1"
            let encoded = Data(key.utf8).base64EncodedString()
            let raw = "\(url)\nAPI Key: \(encoded)\n模型: \(model)"
            let result = try core.addDSHOnly(raw: raw)
            t.equal(result.entry.targets, ["dsh"], "只写 DSH")
            t.equal(result.entry.models, [model], "保留完整模型名")
            t.expect(result.entry.isDSHOnly && !result.entry.healthColor.ok, "已配置待验证")
            t.expect(core.history.findActiveByKey(key)?.isDSHOnly == true, "保存专用范围")
            t.contains(env.read("dsh.yaml"), model, "模型已同步")
            do { _ = try core.syncTarget(entryIDPrefix: result.entry.id, target: "ccswitch"); t.expect(false, "阻止同步到不兼容目标") } catch { t.contains(error.localizedDescription, "仅配置给 DSH", "阻止同步到不兼容目标") }
            do { _ = try core.refreshModels(entryIDPrefix: result.entry.id); t.expect(false, "阻止常规刷新") } catch { t.contains(error.localizedDescription, "请在 DSH 内验证", "阻止常规刷新") }
            do {
                _ = try core.addDSHOnly(raw: "\(url)\n\(key)")
                t.expect(false, "要求显式模型 ID")
            } catch {
                t.contains(error.localizedDescription, "完整模型 ID", "要求显式模型 ID")
            }
            let revised = try core.addDSHOnly(raw: raw, models: ["example/deepseek-next"])
            t.equal(revised.entry.id, result.entry.id, "重导更新原记录")
            let profileDir = env.dir + "/profiles/web"
            try FileManager.default.createDirectory(atPath: profileDir, withIntermediateDirectories: true)
            env.write("profiles/web/cordis.patch.yml", "- id: llm-pi-ai\n  config:\n    providers: {}\n")
            _ = try core.syncTarget(entryIDPrefix: revised.entry.id, target: "dsh")
            try FileManager.default.removeItem(atPath: env.dir + "/dsh.yaml")
            guard var claimed = t.notNil(core.history.find(idPrefix: revised.entry.id), "已认领 DSH 路由") else { return }
            claimed.dshMissingAt = Date().timeIntervalSince1970 - 4 * 86400
            try core.history.update(claimed)
            _ = core.reconcileDSH()
            t.equal(core.history.find(idPrefix: claimed.id)?.targets, ["dsh"], "启动导入 settings 后保留实际 profile 路由")
            t.expect(core.history.find(idPrefix: claimed.id)?.dshMissingAt == nil, "已找到 Cordis 路由，清除缺失标记")
            t.equal(try core.dshConverge(keepLatest: 0), [], "显式收敛也保留 Cordis 路由")
            t.equal(server.countRequests("/v1/models"), 0, "未发外部目录探测")
            t.equal(server.countRequests("/v1/chat/completions"), 0, "未发外部聊天探测")
        }
        h.runSuite("导入管线.Anthropic 原生协议") { t in
            let (env, core) = makeEnv("pipe-native-anthropic")
            defer { env.cleanup() }
            let server = try! MockHTTPServer(mode: .nativeAnthropic)
            do {
                let result = try core.add(raw: """
                    接口地址：http://127.0.0.1:\(server.port)/v1/messages
                    API Key：sk-native0000000001
                    Anthropic / Claude 原生协议
                    """, ccOverride: true, cpaOverride: false, dshOverride: false, force: false)
                t.expect(result.ok, "原生协议说明可正常导入")
                t.equal(HistoryStore().snapshot().first?.apiStyle, "anthropic", "导入保存协议")
                t.equal(result.entry.models, ["claude-sonnet-4-6"], "使用真实目录模型")
                t.equal(result.entry.targets, ["ccswitch"], "路由到 Claude 配置")
            } catch { t.expect(false, "原生协议导入失败: \(error.localizedDescription)") }
        }

        // MARK: - 路由矩阵:模型家族 → 目标 app → 落点文件

        h.runSuite("导入管线.路由矩阵") { t in
            // claude 系 → app_type=claude + claude.json
            let (e1, c1) = makeEnv("pipe-route-claude")
            defer { e1.cleanup() }
            let r1 = try! c1.add(raw: "https://route.example.com/v1 sk-routeclaude1111111",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["claude-sonnet-4-5"], force: true, appType: "claude", appTypeForced: true)
            t.equal(r1.entry.targets, ["ccswitch"], "[claude] targets")
            let row1 = try! db(e1).query("SELECT app_type, settings_config FROM providers WHERE id=?", [r1.entry.ccProviderID!])
            t.equal(row1[0][0], "claude", "[claude] DB app_type")
            t.contains(row1[0][1] ?? "", "claude-sonnet-4-5", "[claude] DB settings_config 含模型")
            t.contains(row1[0][1] ?? "", "sk-routeclaude1111111", "[claude] DB settings_config 含 key")
            // cc-switch 运行时 KeyDrop 不直写 live(防 settings_config 回写腐败,见 CCSwitchWriter.add 注释);
            // 改断言 DB settings_config(永远写入)。live 门控由独立测试「live 门控」覆盖。
            let cfg1 = row1[0][1] ?? ""
            t.contains(cfg1, "ANTHROPIC_AUTH_TOKEN", "[claude] settings_config 含 token 键")
            t.contains(cfg1, "https://route.example.com/v1", "[claude] base URL 原样写入")

            // gpt 系 → app_type=codex + codex.toml + auth.json
            let (e2, c2) = makeEnv("pipe-route-codex")
            defer { e2.cleanup() }
            let r2 = try! c2.add(raw: "https://route.example.com/v1 sk-routegpt2222222222",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["gpt-5.6-sol"], force: true, appType: "codex", appTypeForced: true)
            t.equal(r2.entry.targets, ["ccswitch-codex"], "[codex] targets")
            let row2 = try! db(e2).query("SELECT app_type FROM providers WHERE id=?", [r2.entry.ccProviderID!])
            t.equal(row2[0][0], "codex", "[codex] DB app_type")
            let toml = e2.read("codex.toml")
            t.contains(toml, "model = \"gpt-5.6-sol\"", "[codex] 激活模型")
            t.contains(toml, "experimental_bearer_token = \"sk-routegpt2222222222\"", "[codex] token")
            t.contains(e2.read("codex-auth.json"), "sk-routegpt2222222222", "[codex] auth.json key")

            // 其他家族 → app_type=opencode + opencode.json
            let (e3, c3) = makeEnv("pipe-route-opencode")
            defer { e3.cleanup() }
            let r3 = try! c3.add(raw: "https://route.example.com/v1 sk-routeglm3333333333",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["glm-5.2"], force: true, appType: "opencode", appTypeForced: true)
            t.equal(r3.entry.targets, ["ccswitch-opencode"], "[opencode] targets")
            let row3 = try! db(e3).query("SELECT app_type FROM providers WHERE id=?", [r3.entry.ccProviderID!])
            t.equal(row3[0][0], "opencode", "[opencode] DB app_type")
            let oc = e3.read("opencode.json")
            t.contains(oc, "sk-routeglm3333333333", "[opencode] apiKey 写入")
            t.contains(oc, "glm-5.2", "[opencode] 模型写入")

            // deepseek + DSH 开 → dsh.yaml route + 凭证
            let (e4, c4) = makeEnv("pipe-route-dsh")
            defer { e4.cleanup() }
            let r4 = try! c4.add(raw: "https://route.example.com/v1 sk-routeds4444444444",
                                 ccOverride: true, cpaOverride: false, dshOverride: true,
                                 models: ["deepseek-v4-pro"], force: true, appType: "opencode", appTypeForced: true)
            t.contains(r4.entry.targets.joined(separator: ","), "dsh", "[dsh] targets")
            t.contains(e4.read("dsh.yaml"), DSHWriter.routeKey(providerID: r4.entry.id), "[dsh] route 写入")
            t.contains(e4.read("dsh.yaml"), "https://route.example.com/v1", "[dsh] baseURL 写入")
            t.contains(e4.read("dsh-creds.yaml"), "sk-routeds4444444444", "[dsh] 凭证写入")

            // CPA 开 → config.yaml 聚合条目
            let (e5, c5) = makeEnv("pipe-route-cpa")
            defer { e5.cleanup() }
            e5.write("cpa-config.yaml", "port: 18317\n")
            let r5 = try! c5.add(raw: "https://route.example.com/v1 sk-routecpa555555555",
                                 ccOverride: false, cpaOverride: true, dshOverride: false, force: true)
            t.contains(r5.entry.targets.joined(separator: ","), "cpa", "[cpa] targets")
            t.contains(e5.read("cpa-config.yaml"), "sk-routecpa555555555", "[cpa] key 写入")
            t.contains(e5.read("cpa-config.yaml"), "https://route.example.com/v1", "[cpa] base-url 写入")
        }

        h.runSuite("导入管线.单行 URL+key 不触发订阅请求") { t in
            let (env, core) = makeEnv("pipe-single-line-url-key")
            defer { env.cleanup() }
            let server = try MockHTTPServer()
            let key = "sk-single-line-url-key-fixture"
            let result = try core.add(
                raw: "http://127.0.0.1:\(server.port)/v1 \(key)",
                ccOverride: true, grokOverride: false, cpaOverride: false,
                dshOverride: false, models: ["gpt-5.6-sol"], force: true,
                appType: "codex", appTypeForced: true
            )
            t.expect(result.ok, "单行 URL + key 仍可导入")
            t.equal(server.totalRequestCount, 0, "凭据文本不会被当作远端订阅 URL 拉取")
        }

        // MARK: - URL 规范化:同一粘贴 URL 在不同目标里的正确形态

        h.runSuite("导入管线.URL 规范化按目标") { t in
            let rawURL = "https://norm.example.com"   // 无 /v1:claude 原样,opencode/codex 补 /v1
            // claude:anthropic base 无 /v1 语义,原样写入
            let (e1, c1) = makeEnv("pipe-url-claude")
            defer { e1.cleanup() }
            _ = try! c1.add(raw: "\(rawURL) sk-urlnormclaude11111", ccOverride: true, cpaOverride: false,
                            dshOverride: false, models: ["claude-sonnet-4-5"], force: true,
                            appType: "claude", appTypeForced: true)
            let cfgUrlClaude = (try? db(e1).scalar("SELECT settings_config FROM providers WHERE app_type='claude' LIMIT 1")) ?? "{}"
            t.contains(cfgUrlClaude, "\"ANTHROPIC_BASE_URL\":\"\(rawURL)\"",
                       "[claude] settings_config base URL 原样(不补 /v1)")
            t.expect(!cfgUrlClaude.contains("\(rawURL)/v1"), "[claude] claude 不补 /v1")

            // codex:openai 语义必须带 /v1
            let (e2, c2) = makeEnv("pipe-url-codex")
            defer { e2.cleanup() }
            _ = try! c2.add(raw: "\(rawURL) sk-urlnormcodex222222", ccOverride: true, cpaOverride: false,
                            dshOverride: false, models: ["gpt-5.6-sol"], force: true,
                            appType: "codex", appTypeForced: true)
            t.contains(e2.read("codex.toml"), "base_url = \"\(rawURL)/v1\"", "[codex] base_url 补 /v1")
            // endpoint DB 行记录原始 URL,去重比较在查询侧规范化
            let ep2 = try! db(e2).scalar("SELECT url FROM provider_endpoints")
            t.equal(ep2, rawURL, "[codex] endpoint 记录原始 URL")

            // opencode:同 codex 补 /v1,endpoint 行存规范化 URL
            let (e3, c3) = makeEnv("pipe-url-opencode")
            defer { e3.cleanup() }
            _ = try! c3.add(raw: "\(rawURL) sk-urlnormoc33333333", ccOverride: true, cpaOverride: false,
                            dshOverride: false, models: ["glm-5.2"], force: true,
                            appType: "opencode", appTypeForced: true)
            t.contains(e3.read("opencode.json"), "\"baseURL\" : \"\(rawURL)/v1\"", "[opencode] baseURL 补 /v1")
            let ep3 = try! db(e3).scalar("SELECT url FROM provider_endpoints")
            t.equal(ep3, "\(rawURL)/v1", "[opencode] endpoint 存规范化 URL")

            // 粘贴完整接口路径 → 自动剥到 base
            let (e4, c4) = makeEnv("pipe-url-path")
            defer { e4.cleanup() }
            let r4 = try! c4.add(raw: "https://path.example.com/v1/chat/completions sk-urlpath444444444",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["glm-5.2"], force: true, appType: "opencode", appTypeForced: true)
            t.equal(r4.entry.url, "https://path.example.com/v1", "[path] 接口路径剥为 base URL")
            t.contains(e4.read("opencode.json"), "https://path.example.com/v1", "[path] 落盘为 base")
        }

        // MARK: - 粘贴格式 × 端到端落点(每种格式都要能走到正确的目标)

        h.runSuite("导入管线.Base64 标签不会写成模型") { t in
            for gap in ["", "\n"] {
                let (env, core) = makeEnv("pipe-annotated-base64-\(gap.isEmpty)")
                defer { env.cleanup() }
                let server = try MockHTTPServer(mode: .openAI)
                let key = "sk-pipeline-encoded-1234567890123456-\(gap.isEmpty)"
                let encoded = Data(key.utf8).base64EncodedString()
                let raw = "baseurl：http://127.0.0.1:\(server.port)/v1\nkey (Base64)：\(gap)\(encoded)"
                let added = try core.add(raw: raw, ccOverride: true, grokOverride: false,
                                         cpaOverride: false, dshOverride: false)
                t.expect(added.ok, "带注解的编码凭据导入成功")
                t.equal(added.entry.key, key, "账本保存解码凭据")
                t.equal(added.entry.models, ["gpt-5.6-sol", "glm-5.2"], "只导入网关实际模型")
                t.equal(added.entry.targets, ["ccswitch-codex"], "按模型正确分发，不再写入默认 OpenCode")
                t.expect(!env.read("codex.toml").lowercased().contains("base64"), "编码说明不写入客户端")
                t.contains(env.read("codex.toml"), "model = \"gpt-5.6-sol\"", "激活真实模型")
                t.equal(core.history.find(idPrefix: added.entry.id)?.models, added.entry.models, "账本与产物一致")
            }
        }
        h.runSuite("导入管线.刷新修复旧 Base64 错误模型") { t in
            let (env, core) = makeEnv("pipe-legacy-base64-repair")
            defer { env.cleanup() }
            let server = try MockHTTPServer(mode: .openAI)
            let key = "sk-legacy-encoded-1234567890123456"
            let raw = "baseurl: http://127.0.0.1:\(server.port)/v1\nkey (Base64):\n\(Data(key.utf8).base64EncodedString())"
            let added = try core.add(raw: raw, ccOverride: true, grokOverride: false,
                                     cpaOverride: false, dshOverride: false,
                                     models: ["(Base64):"], force: true, appType: "opencode", appTypeForced: true)
            t.equal(added.entry.models, ["(Base64):"], "复现旧版已写入的错误模型")
            _ = try core.refreshModels(entryIDPrefix: added.entry.id)
            let repaired = core.history.find(idPrefix: added.entry.id)!
            t.equal(repaired.models, ["gpt-5.6-sol", "glm-5.2"], "刷新采用网关实际模型")
            t.equal(repaired.targets, ["ccswitch-codex"], "旧 OpenCode 条目迁移到正确客户端")
            t.expect(!env.read("opencode.json").contains("(Base64):"), "移除旧错误模型产物")
            t.contains(env.read("codex.toml"), "model = \"gpt-5.6-sol\"", "修复真实客户端激活配置")
        }
        h.runSuite("导入管线.格式端到端") { t in
            // JSON(openai 风格字段)
            let (e1, c1) = makeEnv("pipe-fmt-json")
            defer { e1.cleanup() }
            let r1 = try! c1.add(raw: "{\"base_url\":\"https://fmt.example.com/v1\",\"api_key\":\"sk-fmtjson111111111\",\"model\":\"gpt-5.6-sol\"}",
                                 ccOverride: true, cpaOverride: false, dshOverride: false, force: true)
            t.contains(r1.entry.targets.joined(separator: ","), "ccswitch-codex", "[JSON] 路由 codex")
            t.contains(e1.read("codex.toml"), "sk-fmtjson111111111", "[JSON] key 落盘")

            // JSON(anthropic 风格字段)
            let (e2, c2) = makeEnv("pipe-fmt-anthropic")
            defer { e2.cleanup() }
            let r2 = try! c2.add(raw: "{\"ANTHROPIC_BASE_URL\":\"https://fmt.example.com\",\"ANTHROPIC_AUTH_TOKEN\":\"sk-fmtanth22222222\"}",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["claude-sonnet-4-5"], force: true, appType: "claude", appTypeForced: true)
            t.equal(r2.entry.key, "sk-fmtanth22222222", "[ANTHROPIC JSON] key 提取")
            t.equal(r2.entry.url, "https://fmt.example.com", "[ANTHROPIC JSON] url 提取")
            let cfg2 = (try? db(e2).scalar("SELECT settings_config FROM providers WHERE id=?", [r2.entry.ccProviderID!])) ?? "{}"
            t.contains(cfg2, "sk-fmtanth22222222", "[ANTHROPIC JSON] settings_config 落盘")

            // 环境变量格式(单行 KEY=VALUE 空格分隔)
            let (e3, c3) = makeEnv("pipe-fmt-env")
            defer { e3.cleanup() }
            let r3 = try! c3.add(raw: "ANTHROPIC_BASE_URL=https://fmt.example.com ANTHROPIC_AUTH_TOKEN=sk-fmtenv3333333333",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["claude-sonnet-4-5"], force: true, appType: "claude", appTypeForced: true)
            t.equal(r3.entry.key, "sk-fmtenv3333333333", "[ENV] key 提取")
            t.equal(r3.entry.url, "https://fmt.example.com", "[ENV] url 提取")
            let cfg3 = (try? db(e3).scalar("SELECT settings_config FROM providers WHERE id=?", [r3.entry.ccProviderID!])) ?? "{}"
            t.contains(cfg3, "sk-fmtenv3333333333", "[ENV] settings_config 落盘")

            // curl 命令(解析层已有;这里验证写入链路)
            let (e4, c4) = makeEnv("pipe-fmt-curl")
            defer { e4.cleanup() }
            let r4 = try! c4.add(raw: "curl -sS 'https://fmt.example.com/v1/chat/completions' -H 'Authorization: Bearer sk-fmtcurl444444444' -d '{\"model\":\"gpt-5.6-sol\"}'",
                                 ccOverride: true, cpaOverride: false, dshOverride: false, force: true)
            t.equal(r4.entry.key, "sk-fmtcurl444444444", "[curl] key")
            t.equal(r4.entry.model, "gpt-5.6-sol", "[curl] model")
            t.contains(e4.read("codex.toml"), "sk-fmtcurl444444444", "[curl] 落盘 codex")

            // keyhub 风格(标签:URL + APIKEY 短 token)
            let (e5, c5) = makeEnv("pipe-fmt-keyhub")
            defer { e5.cleanup() }
            let r5 = try! c5.add(raw: "OpenAI:https://fmt.example.com/v1\nAPIKEY linuxdo-token12345678",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["glm-5.2"], force: true, appType: "opencode", appTypeForced: true)
            t.equal(r5.entry.key, "linuxdo-token12345678", "[keyhub] 短 token key 提取")
            t.contains(e5.read("opencode.json"), "linuxdo-token12345678", "[keyhub] 落盘 opencode")

            // base64(JSON)
            let (e6, c6) = makeEnv("pipe-fmt-base64")
            defer { e6.cleanup() }
            let inner = "{\"base_url\":\"https://fmt.example.com/v1\",\"api_key\":\"sk-fmtb64666666666\",\"model\":\"gpt-5.6-sol\"}"
            let b64 = Data(inner.utf8).base64EncodedString()
            let r6 = try! c6.add(raw: b64, ccOverride: true, cpaOverride: false, dshOverride: false, force: true)
            t.contains(r6.entry.format, "base64", "[b64] format 标记")
            t.contains(e6.read("codex.toml"), "sk-fmtb64666666666", "[b64] 解码后落盘")
        }

        // MARK: - zip 文件导入

        h.runSuite("导入管线.zip 文件") { t in
            let (env, core) = makeEnv("pipe-zip")
            defer { env.cleanup() }
            let src = env.dir + "/zipsrc"
            try! FileManager.default.createDirectory(atPath: src, withIntermediateDirectories: true)
            let json = "{\"base_url\":\"https://zip.example.com/v1\",\"api_key\":\"sk-zipfile7777777777\",\"model\":\"gpt-5.6-sol\"}"
            try! json.write(toFile: src + "/config.json", atomically: true, encoding: .utf8)
            let zipPath = env.dir + "/bundle.zip"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proc.arguments = ["-q", "-j", zipPath, src + "/config.json"]
            try! proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                t.expect(false, "zip 制作失败")
                return
            }
            let r = try! core.add(raw: zipPath, ccOverride: true, cpaOverride: false, dshOverride: false, force: true)
            t.contains(r.entry.format, "zip", "[zip] format 标记: \(r.entry.format)")
            t.contains(r.entry.format, "json", "[zip] 内层格式: \(r.entry.format)")
            t.equal(r.entry.key, "sk-zipfile7777777777", "[zip] key 解析")
            t.contains(env.read("codex.toml"), "sk-zipfile7777777777", "[zip] 落盘 codex")
        }

        // MARK: - 网关模型列表驱动的选择路径(真实测试流程,非 force)

        h.runSuite("导入管线.网关模型自动导入") { t in
            // ≤5 个模型:全部导入(混合家族)→ 路由 codex → 激活模型取 gpt 系
            let (e1, c1) = makeEnv("pipe-auto5")
            defer { e1.cleanup() }
            guard let srv = try? MockHTTPServer(mode: .openAI) else {
                t.expect(false, "mock 启动失败"); return
            }
            let r1 = try! c1.add(raw: "http://127.0.0.1:\(srv.port) sk-auto5models1111111",
                                 ccOverride: true, cpaOverride: false, dshOverride: false, force: false)
            t.equal(r1.entry.models, ["gpt-5.6-sol", "glm-5.2"], "[≤5] 全量导入")
            t.equal(r1.entry.targets, ["ccswitch-codex"], "[≤5] 混合家族路由 codex")
            t.contains(e1.read("codex.toml"), "model = \"gpt-5.6-sol\"", "[≤5] 激活模型家族过滤生效")

            // >5 个模型:走选择器;勾选子集
            let (e2, c2) = makeEnv("pipe-many")
            defer { e2.cleanup() }
            guard let srv2 = try? MockHTTPServer(mode: .manyModels) else {
                t.expect(false, "mock2 启动失败"); return
            }
            var pickerGot: [String]? = nil
            let r2 = try! c2.add(raw: "http://127.0.0.1:\(srv2.port) sk-manymodels11111111",
                                 ccOverride: true, cpaOverride: false, dshOverride: false, force: false) { options in
                pickerGot = options
                return ["model-3-sample"]
            }
            t.equal(pickerGot?.count, 8, "[>5] 选择器收到全量列表")
            t.equal(r2.entry.models, ["model-3-sample"], "[>5] 只导入勾选子集")
            t.contains(e2.read("opencode.json"), "model-3-sample", "[>5] 勾选模型落盘")

            // 选择器取消 → 不写入
            let (e3, c3) = makeEnv("pipe-cancel")
            defer { e3.cleanup() }
            do {
                _ = try c3.add(raw: "http://127.0.0.1:\(srv2.port) sk-canceltest11111111",
                               ccOverride: true, cpaOverride: false, dshOverride: false, force: false) { _ in [] }
                t.expect(false, "取消应抛错")
            } catch {
                t.contains(error.localizedDescription, "已取消", "取消报错")
            }
            t.expect(c3.history.findActiveByKey("sk-canceltest11111111") == nil, "取消后不建条目")

            // 网关无模型列表 + 粘贴了模型:逐一验证后导入
            let (e4, c4) = makeEnv("pipe-chatok")
            defer { e4.cleanup() }
            guard let srv4 = try? MockHTTPServer(mode: .chatOK) else {
                t.expect(false, "mock4 启动失败"); return
            }
            let r4 = try! c4.add(raw: "http://127.0.0.1:\(srv4.port) sk-chatokmodel1111111 gpt-5.6-sol",
                                 ccOverride: true, cpaOverride: false, dshOverride: false, force: false)
            t.equal(r4.entry.models, ["gpt-5.6-sol"], "[chatOK] 贴入模型验证通过后导入")
            t.contains(e4.read("codex.toml"), "model = \"gpt-5.6-sol\"", "[chatOK] 落盘 codex")
        }

        h.runSuite("导入管线.显式模型不在目录") { t in
            let (env, core) = makeEnv("pipe-partial-catalog")
            defer { env.cleanup() }
            guard let srv = try? MockHTTPServer(mode: .partialCatalog) else {
                t.expect(false, "mock 启动失败")
                return
            }
            do {
                let r = try core.add(raw: "http://127.0.0.1:\(srv.port)/v1 sk-partialcatalog0001 z-ai/glm-5.3",
                                    ccOverride: true, cpaOverride: false, dshOverride: false, force: false)
                t.equal(r.entry.models, ["z-ai/glm-5.3"], "目录缺模型时导入手填模型")
            } catch {
                t.expect(false, "目录缺模型但 chat 可用时应导入: \(error.localizedDescription)")
            }
            guard let srv2 = try? MockHTTPServer(mode: .openAI) else {
                t.expect(false, "mock2 启动失败")
                return
            }
            do {
                let r = try core.add(raw: "http://127.0.0.1:\(srv2.port) sk-partialcatalog0002 z-ai/glm-5.3",
                                    ccOverride: true, cpaOverride: false, dshOverride: false, force: false)
                t.equal(r.entry.models, ["z-ai/glm-5.3"], "目录可用时仍优先导入手填模型")
            } catch {
                t.expect(false, "目录可用但手填模型应导入: \(error.localizedDescription)")
            }
        }

        // 粘贴文本里的模型名过期/是噪声,但 key 本身可用:不能因它整次导入失败,
        // 应回落到站点目录(此 mock 下 CLI 自动排除限流模型,只剩 free 模型)
        h.runSuite("导入管线.贴入模型失效回落目录") { t in
            let (env, core) = makeEnv("pipe-stale-pasted")
            defer { env.cleanup() }
            guard let srv = try? MockHTTPServer(mode: .selectiveModelQuota) else {
                t.expect(false, "mock 启动失败")
                return
            }
            do {
                let r = try core.add(raw: "http://127.0.0.1:\(srv.port)/v1 sk-stalepasted0001 gpt-5.1-retired",
                                    ccOverride: true, cpaOverride: false, dshOverride: false, force: false)
                t.equal(r.entry.models, ["z-ai/glm-5.3-free"], "回落目录并排除限流模型")
                t.expect(!(r.entry.models ?? []).contains("gpt-5.1-retired"), "已验证失败的贴入模型不得写入")
            } catch {
                t.expect(false, "key 可用时贴入模型失效应回落目录: \(error.localizedDescription)")
            }
            // --model 显式指定则不偷换:全挂必须报错
            do {
                _ = try core.add(raw: "http://127.0.0.1:\(srv.port)/v1 sk-stalepasted0002",
                                 ccOverride: true, cpaOverride: false, dshOverride: false,
                                 models: ["gpt-5.1-retired"], force: false)
                t.expect(false, "--model 全部验证失败应报错")
            } catch {
                t.contains(error.localizedDescription, "均验证失败", "--model 失败报验证错误")
            }
        }

        // 什么都没改的编辑不应触发整套同步
        h.runSuite("导入管线.编辑无变更") { t in
            let (env, core) = makeEnv("pipe-edit-noop")
            defer { env.cleanup() }
            guard let srv = try? MockHTTPServer(mode: .openAI) else {
                t.expect(false, "mock 启动失败")
                return
            }
            guard let r = try? core.add(raw: "http://127.0.0.1:\(srv.port)/v1 sk-editnoop000001 gpt-5.6-sol",
                                        ccOverride: true, cpaOverride: false, dshOverride: false, force: false) else {
                t.expect(false, "导入失败")
                return
            }
            t.equal(try? core.editEntry(entryIDPrefix: r.entry.id), "无变更", "无参数编辑 → 无变更")
            t.equal(try? core.editEntry(entryIDPrefix: r.entry.id, models: [], name: ""), "无变更", "空参数编辑 → 无变更")
        }

        // MARK: - 点分模型名不误杀(真实事故:stepfun step_plan 7 选 5 只剩 1)

        h.runSuite("导入管线.点分模型名不误杀") { t in
            // add + picker:勾选含点分名的子集,不得被 looksLikeModel 域名规则静默过滤
            let (env, core) = makeEnv("pipe-dotted")
            defer { env.cleanup() }
            guard let srv = try? MockHTTPServer(mode: .dottedModels) else {
                t.expect(false, "mock 启动失败"); return
            }
            let picked = ["step-3.7-flash", "step-3.5-flash", "step-3.5-flash-2603", "step-image-edit-2"]
            let r = try! core.add(raw: "http://127.0.0.1:\(srv.port) sk-dottedmodels11111111",
                                  ccOverride: true, cpaOverride: false, dshOverride: false, force: false) { _ in picked }
            // 勾选 4 个(含 3 个点分名):修复前 strict 过滤只剩无点的 step-image-edit-2
            t.equal(r.entry.models, picked, "[add] 勾选的点分模型全部保留")
            t.equal(r.entry.model, picked.first, "[add] model=勾选第一个")
            t.contains(env.read("opencode.json"), "step-3.7-flash", "[add] 点分模型落盘 opencode")

            // refresh:弹窗选项必须是原始 /models 列表,点分名不得被预杀
            var refreshGot: [String]? = nil
            let msg = try! core.refreshModels(entryIDPrefix: r.entry.id) { options in
                refreshGot = options
                return picked
            }
            t.notNil(refreshGot)
            t.equal(refreshGot?.count, 7, "[refresh] 选项含全部 7 个原始模型")
            t.expect(refreshGot?.contains("step-3.7-flash") == true, "[refresh] 点分模型在选项中")
            t.contains(msg, "已更新 4 个", "[refresh] 勾选子集照常更新")
            let e1 = core.history.snapshot().first { $0.id == r.entry.id }
            t.equal(e1?.models, picked, "[refresh] 条目模型保持勾选子集")
        }

        // MARK: - 刷新同步 CPA 聚合条目模型列表(整体替换,取消勾选的同步移除)

        h.runSuite("Regression.refresh 同步 CPA 模型列表") { t in
            let env = try! TestEnv("reg-cpa-refresh")
            defer { env.cleanup() }
            env.write("cpa-config.yaml", "port: 18317\napi-keys:\n  - sk-client000000000\n")
            guard let srv = try? MockHTTPServer(mode: .dottedModels) else {
                t.expect(false, "mock 启动失败"); return
            }
            let core = Core()
            let r = try! core.add(raw: "http://127.0.0.1:\(srv.port) sk-cparefresh00000001",
                                  ccOverride: false, cpaOverride: true, dshOverride: false, force: false) { _ in
                ["step-3.7-flash", "step-image-edit-2"]
            }
            t.expect(r.ok, "导入成功")
            var cfg = env.read("cpa-config.yaml")
            t.contains(cfg, "- name: step-3.7-flash", "初选模型写入 CPA")
            t.expect(!cfg.contains("step-3.5-flash"), "未选模型不在 CPA")

            // 刷新重选 → CPA 模型列表整体替换
            let msg = try! core.refreshModels(entryIDPrefix: r.entry.id) { _ in
                ["step-3.5-flash", "step-5-preview", "step-image-edit-2"]
            }
            t.contains(msg, "CPA", "刷新消息含 CPA 同步结果")
            cfg = env.read("cpa-config.yaml")
            t.contains(cfg, "- name: step-3.5-flash", "新勾选模型写入")
            t.contains(cfg, "- name: step-5-preview", "新勾选模型写入 2")
            t.contains(cfg, "alias: step-3.5-flash", "alias 同步写入")
            t.expect(!cfg.contains("step-3.7-flash"), "被取消勾选的模型同步移除")
            t.contains(cfg, "sk-cparefresh00000001", "key 保留不动")
        }

        // MARK: - 代理随写传播

        h.runSuite("导入管线.代理传播") { t in
            let (env, core) = makeEnv("pipe-proxy")
            defer { env.cleanup() }
            env.write("cpa-config.yaml", "port: 18317\n")
            let r = try! core.add(raw: "https://proxy.example.com/v1 sk-proxytest11111111",
                                  ccOverride: true, cpaOverride: true, dshOverride: false,
                                  models: ["claude-sonnet-4-5"], force: true,
                                  appType: "claude", appTypeForced: true,
                                  proxy: "http://127.0.0.1:7890")
            t.expect(r.ok, "带代理导入成功")
            let cfgProxy = (try? db(env).scalar("SELECT settings_config FROM providers WHERE id=?", [r.entry.ccProviderID!])) ?? "{}"
            t.contains(cfgProxy, "http://127.0.0.1:7890", "[claude] 代理写入 settings_config")
            let cpa = env.read("cpa-config.yaml")
            // yamlScalar 对含冒号的 URL 加双引号
            t.contains(cpa, "proxy-url: \"http://127.0.0.1:7890\"", "[cpa] 代理写入条目")
        }

        // MARK: - 幂等更新:改模型重新导入 → 目标同步刷新

        h.runSuite("导入管线.幂等改模型") { t in
            let (env, core) = makeEnv("pipe-idem")
            defer { env.cleanup() }
            let raw = "https://idem.example.com/v1 sk-idemmodel11111111"
            _ = try! core.add(raw: raw, ccOverride: true, cpaOverride: false, dshOverride: false,
                              models: ["gpt-5.6-sol"], force: true, appType: "codex", appTypeForced: true)
            t.contains(env.read("codex.toml"), "model = \"gpt-5.6-sol\"", "[幂等前] 模型 A")
            // 同 key 同 URL,换模型重导 → 同条目刷新,codex 配置同步
            let second = try! core.add(raw: raw, ccOverride: true, cpaOverride: false, dshOverride: false,
                                       models: ["gpt-5.6-mini"], force: true, appType: "codex", appTypeForced: true)
            t.equal(second.entry.id, firstID(core, key: "sk-idemmodel11111111"), "同条目幂等")
            t.contains(env.read("codex.toml"), "model = \"gpt-5.6-mini\"", "[幂等后] 模型同步为 B")
            t.expect(!env.read("codex.toml").contains("model = \"gpt-5.6-sol\""), "[幂等后] 旧模型无残留")
        }

        // MARK: - live 一致性:导入即把 live 写成与 DB current 相同的 env(运行态无关)
        // 两类回写事故对称,根源都是「live 与 DB current 漂移」:
        // 事故一:运行中写 live → cc-switch 回写进陈旧内存 current(旧 provider 行);
        // 事故二(2026-09-25 sub.tidalrelay):运行中只写 DB → live 停留在旧环境(用户此前
        //   直连 CPA 127.0.0.1:8317),用户激活新 provider 时 cc-switch 按 DB is_current
        //   把过期 live 整块回写进新行,baseURL/key 直接变成 CPA 的。
        // 修复:无论运行态,导入即同步 live,使 live ≡ DB current → 回写退化为 no-op。
        // PROXY_MANAGED(cc-switch 本地代理接管)仍不得直写。

        h.runSuite("导入管线.live 一致性") { t in
            // cc-switch 运行(FAKE=1,harness 默认)→ live 与 DB 同步写入
            let (e1, c1) = makeEnv("pipe-livegate-running")
            defer { e1.cleanup() }
            _ = try! c1.add(raw: "https://gate.example.com/v1 sk-gaterun1111111111",
                             ccOverride: true, cpaOverride: false, dshOverride: false,
                             models: ["claude-sonnet-4-5"], force: true, appType: "claude", appTypeForced: true)
            t.contains(e1.read("claude.json"), "sk-gaterun1111111111",
                       "[运行] live claude.json 同步写入(与 DB current 一致)")
            let cfgRun = (try? db(e1).scalar("SELECT settings_config FROM providers WHERE app_type='claude' LIMIT 1")) ?? "{}"
            t.contains(cfgRun, "sk-gaterun1111111111", "[运行] DB settings_config 仍写入")
            let oldPID = try! db(e1).scalar("SELECT id FROM providers WHERE settings_config LIKE '%sk-gaterun1111111111%'") ?? ""

            let second = try! c1.add(raw: "https://gate-new.example.com/v1 sk-gatenew1111111111",
                                     ccOverride: true, cpaOverride: false, dshOverride: false,
                                     models: ["claude-opus-4-1"], force: true,
                                     appType: "claude", appTypeForced: true)
            t.expect(second.ok, "[运行] 导入第二个 provider 成功")
            t.contains(e1.read("claude.json"), "sk-gatenew1111111111", "[运行] live 跟随新 current provider")
            t.contains(e1.read("claude.json"), "gate-new.example.com", "[运行] live base_url 跟随新 provider")
            t.expect(!e1.read("claude.json").contains("sk-gaterun1111111111"), "[运行] 旧 provider key 不残留在 live")

            // 事故二回归复现:cc-switch 按 DB is_current 选目标行,把 live 原样回写进
            // 当前行。live ≡ current 行 env → 回写是 no-op,新行不被陈旧环境污染。
            let curPID = try! db(e1).scalar("SELECT id FROM providers WHERE is_current=1 AND app_type='claude'") ?? ""
            let live = e1.read("claude.json")
            try! db(e1).run("UPDATE providers SET settings_config=? WHERE id=?", [live, curPID])
            let curAfter = try! db(e1).scalar("SELECT settings_config FROM providers WHERE id=?", [curPID]) ?? ""
            t.contains(curAfter, "sk-gatenew1111111111", "[回写模拟] 当前行 key 不变(回写 no-op)")
            t.contains(curAfter, "gate-new.example.com/v1", "[回写模拟] 当前行 base_url 不变")
            // live 与 DB 仅 JSON 排版差异(pretty vs 紧凑),语义一致即回写无害
            t.expect(!curAfter.contains("sk-gaterun1111111111"), "[回写模拟] 陈旧环境未随回写复活")
            // 旧行(非 current)也不被波及
            let oldAfter = try! db(e1).scalar("SELECT settings_config FROM providers WHERE id=?", [oldPID]) ?? ""
            t.contains(oldAfter, "sk-gaterun1111111111", "[回写模拟] 旧 provider 行保持自身环境")
            t.contains(oldAfter, "gate.example.com/v1", "[回写模拟] 旧行 base_url 不变")

            // PROXY_MANAGED:cc-switch 本地代理接管中,live 不得被直写覆盖
            e1.write("claude.json", "{\"env\":{\"ANTHROPIC_AUTH_TOKEN\":\"PROXY_MANAGED\",\"ANTHROPIC_BASE_URL\":\"http://127.0.0.1:15721\"}}")
            _ = try! c1.add(raw: "https://gate-third.example.com/v1 sk-gateproxy11111111",
                            ccOverride: true, cpaOverride: false, dshOverride: false,
                            models: ["claude-sonnet-4-5"], force: true,
                            appType: "claude", appTypeForced: true)
            t.contains(e1.read("claude.json"), "PROXY_MANAGED", "[代理托管] live 保持 PROXY_MANAGED")
            let cfgProxy = (try? db(e1).scalar(
                "SELECT settings_config FROM providers WHERE settings_config LIKE '%sk-gateproxy11111111%'")) ?? "{}"
            t.contains(cfgProxy, "sk-gateproxy11111111", "[代理托管] DB 行仍正常写入")

            // cc-switch 未运行(FAKE=0)→ 同样直写 live(行为不变)
            setenv("KEYDROP_FAKE_CC_RUNNING", "0", 1)
            defer { setenv("KEYDROP_FAKE_CC_RUNNING", "1", 1) }
            let (e2, c2) = makeEnv("pipe-livegate-direct")
            defer { e2.cleanup() }
            _ = try! c2.add(raw: "https://gate.example.com/v1 sk-gatedirect1111111",
                            ccOverride: true, cpaOverride: false, dshOverride: false,
                            models: ["claude-sonnet-4-5"], force: true, appType: "claude", appTypeForced: true)
            t.contains(e2.read("claude.json"), "sk-gatedirect1111111", "[直连] 写 live claude.json")
        }
    }

    private static func firstID(_ core: Core, key: String) -> String {
        core.history.findActiveByKey(key)?.id ?? ""
    }
}
