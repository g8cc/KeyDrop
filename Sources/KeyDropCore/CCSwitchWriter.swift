import Foundation
import AppKit
import Darwin

public struct CCAddResult {
    public let providerID: String
    public let providerName: String
    var renamedFrom: String? = nil
    var renamedTo: String? = nil
    var directMode = false
    var proxyMode = false
    public var activationDeferred = false
    public var warnings: [String] = []
}

enum WriterError: LocalizedError {
    case missingURL
    case missingKey
    case file(String)
    case json(String)
    case currentMutationBlocked(String)

    var errorDescription: String? {
        switch self {
        case .missingURL: return ParseError.noURL.localizedDescription
        case .missingKey: return "缺少 API key"
        case .file(let s): return s
        case .json(let s): return "JSON 处理失败: \(s)"
        case .currentMutationBlocked(let s): return s
        }
    }

    var isCurrentMutationBlocked: Bool {
        if case .currentMutationBlocked = self { return true }
        return false
    }
}

public final class CCSwitchWriter {
    // ══════════════ 写入层不变量(改动任何写入路径前先读这里)══════════════
    // ① 家族不变量:目标 app 与激活模型必须同家族。claude 配置只写 claude 系模型,
    //    codex 只写 gpt 系。模型列表经常跨家族(网关 /models 全量返回、refresh 整体
    //    替换),家族过滤必须收敛在写入层(claudeEnv / resolveCodexModel),
    //    不能依赖调用方传对。无同家族模型时:claude 省略模型键(回退默认),
    //    codex 保留原 model 行;全新 codex 模板不写 model 行。
    // ② 账本不变量:HistoryEntry.targets 的每个 tag 必须对应一个真实存在的外部产物,
    //    且 delete/reconcile 能凭 tag + ccProviderID 认领并清理它。
    //    外部写入失败时不得丢 tag(旧产物还在);回滚/清理成功时不得并 tag(产物已删)。
    // ③ 运行态不变量:cc-switch 已运行时,它的 settings store 可能只在进程启动时加载。
    //    此时 KeyDrop 不得改变 claude/codex 的 current 指针或 live 配置,否则磁盘状态
    //    与 cc-switch UI/内存状态分叉,后续 cc-switch 回写还可能覆盖刚导入的 provider。
    // 场景测试:TestSuite/RegressionTests.swift(写入不变量矩阵 / 账本闭环 add→delete)。
    public init() {}

    public static var dbPath: String {
        ProcessInfo.processInfo.environment["KEYDROP_CC_DB"]
            ?? (NSHomeDirectory() + "/.cc-switch/cc-switch.db")
    }
    public static var switchSettingsPath: String {
        ProcessInfo.processInfo.environment["KEYDROP_CC_SETTINGS"]
            ?? (NSHomeDirectory() + "/.cc-switch/settings.json")
    }
    static public var claudeSettingsPath: String {
        ProcessInfo.processInfo.environment["KEYDROP_CLAUDE_SETTINGS"]
            ?? (NSHomeDirectory() + "/.claude/settings.json")
    }
    static var codexConfigPath: String {
        ProcessInfo.processInfo.environment["KEYDROP_CODEX_CONFIG"]
            ?? (NSHomeDirectory() + "/.codex/config.toml")
    }
    static var codexAuthPath: String {
        ProcessInfo.processInfo.environment["KEYDROP_CODEX_AUTH"]
            ?? (NSHomeDirectory() + "/.codex/auth.json")
    }

    // MARK: - add

    /// - Parameter activate: false = 只写凭据不抢激活(同步/重放语义:
    ///   is_current=0、不动 switch settings 指针)。true = 导入语义(抢激活)。
    ///   审计 2026-11-13:同步菜单曾隐含抢激活,把用户当前用的 provider 静默换掉
    public func add(_ p: ParsedKey, nameOverride: String? = nil, appType: String = "claude", models: [String] = [], proxy: String? = nil, activate: Bool = true) throws -> CCAddResult {
        guard let key = p.key, !key.isEmpty else { throw WriterError.missingKey }
        guard let url = p.url, !url.isEmpty else { throw WriterError.missingURL }
        // 家族过滤必须收敛在写入层,不能依赖调用方传对(文件头不变量①):
        // 未知 appType 走 else 分支会按 claude 写 settings_config
        guard Self.supportedAppTypes().contains(appType) else {
            throw WriterError.file("不支持的 appType: \(appType)(支持: \(Self.supportedAppTypes().joined(separator: "/")))")
        }
        try Self.ensureDB()

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var id = UUID().uuidString.lowercased()
        let name = (nameOverride?.isEmpty == false ? nameOverride! : p.name) ?? defaultName(for: url)
        let wireApi = "responses"
        let fakeRunning = ProcessInfo.processInfo.environment["KEYDROP_FAKE_CC_RUNNING"] == "1"
        let deferActivation = !activate || ((appType == "claude" || appType == "codex") && Self.ccSwitchStateMayBeStale())
        let supportsResponses = appType == "codex" && !fakeRunning && ProviderProbePolicy.isAllowed(base: url, key: key)
            ? APITester.supportsResponsesAPI(base: url, key: key, proxy: proxy) : true
        let apiFormat = supportsResponses ? "openai_responses" : "openai_chat"

        // opencode 双写(DB settings_config + opencode.json)必须共用同一份 modelDict,
        // 否则两路随机后缀会 drift。firstModel 保留用户传入顺序优先级。
        let opencodeModels = models.isEmpty ? (p.model.map { [$0] } ?? []) : models
        let opencodeDict = opencodeModelDict(providerID: id, baseURL: url, models: opencodeModels)

        // 导入来源标记:reconcile 的孤儿收养凭此识别「KeyDrop 临时导入的 provider」。
        // 更新重启 kill 的毫秒级窗口可能留下「产物在、账本无」的孤儿(产物写入先于
        // history.append),收养时 url/key 取自行内、模型取自标记,无需反向解析配置。
        // 常驻入口(syncCPAResident* 的 meta="{}")与用户手写行没有此标记,永不触碰。
        var metaObj: [String: Any] = [
            "keydrop": ["origin": "import", "models": opencodeModels,
                        "probeEnabled": ProviderProbePolicy.isAllowed(base: url, key: key)]
        ]
        if appType == "codex" {
            metaObj["commonConfigEnabled"] = false
            metaObj["endpointAutoSelect"] = true
            metaObj["apiFormat"] = apiFormat
        }
        let meta = try jsonString(metaObj)

        let settingsConfig: String
        if appType == "opencode" {
            settingsConfig = try opencodeSettingsConfig(p, modelDict: opencodeDict)
        } else if appType == "codex" {
            settingsConfig = try codexSettingsConfig(p, models: models, wireApi: wireApi)
        } else {
            settingsConfig = try claudeSettingsConfig(p, models: models, proxy: proxy)
        }

        // 不要在 DB 事务前缓存运行态:cc-switch 可能恰好在导入期间启动。
        // PROXY_MANAGED(代理接管)判定必须在最终写入点现读 live,不能用事务前的旧快照。
        let db = try DB(path: Self.dbPath)
        try db.exec("BEGIN IMMEDIATE")
        var dedupReplacedID: String? = nil
        var reusedProviderID: String? = nil
        do {
            if appType == "opencode" || appType == "codex" {
                let normURL = appType == "opencode" ? opencodeBaseURL(url) : normalizeEndpointURL(url)
                // endpoint url 可能带或不带 /v1/尾部斜杠,规范化后比较
                let candidates = try db.query(
                    "SELECT p.id, e.url, p.settings_config FROM providers p JOIN provider_endpoints e ON p.id=e.provider_id WHERE p.app_type=?",
                    [appType]
                )
                let sameURL = candidates.filter { row in
                    guard row.count > 1, let u = row[1] else { return false }
                    return normalizeEndpointURL(u) == normURL
                }
                // 同 URL 同 key 才是同一凭据的重复导入 → 删除重建(幂等)。
                // 同 URL 不同 key 是多凭据共存:绝不能删旧 provider,否则
                // ① 旧 key 的可用凭据被新导入静默覆盖,② 历史里旧 entry 的
                // ccProviderID 指向已删 provider,变成 delete/reconcile 认领不了的孤儿
                let existing = sameURL.first { row in
                    guard row.count > 2 else { return false }
                    return Self.providerAPIKey(from: row[2] ?? "", appType: appType) == key
                }
                if let existingID = existing?[0] {
                    if deferActivation {
                        // cc-switch 已运行时不能删除它可能仍在内存中持有的 current 行。
                        // 保留主键并原地更新，避免 settings.json/进程缓存指向悬空 ID。
                        id = existingID
                        reusedProviderID = existingID
                    } else {
                        try db.run("DELETE FROM provider_endpoints WHERE provider_id=?", [existingID])
                        try db.run("DELETE FROM providers WHERE id=?", [existingID])
                        dedupReplacedID = existingID
                    }
                }
            }
            if let reusedProviderID {
                try db.run(
                    "UPDATE providers SET name = ?, settings_config = ?, meta = ? WHERE id = ? AND app_type = ?",
                    [name, settingsConfig, meta, reusedProviderID, appType]
                )
                try db.run("DELETE FROM provider_endpoints WHERE provider_id=?", [reusedProviderID])
            } else {
                // cc-switch sorts by COALESCE(sort_index, 999999), then created_at ASC.
                // NULL therefore goes to the end regardless of is_current. Shift the
                // existing explicit order in this transaction and reserve index 0 for
                // the newly imported provider.
                try db.run(
                    "UPDATE providers SET sort_index = sort_index + 1 WHERE app_type = ? AND sort_index IS NOT NULL",
                    [appType]
                )
                try db.run(
                    """
                    INSERT INTO providers
                    (id, app_type, name, settings_config, website_url, category,
                     created_at, sort_index, notes, icon, icon_color, meta, is_current, in_failover_queue)
                    VALUES (?, ?, ?, ?, NULL, NULL, ?, 0, NULL, NULL, NULL, ?, ?, 0)
                    """,
                    [id, appType, name, settingsConfig, now, meta, deferActivation ? 0 : 1]
                )
            }
            if !deferActivation {
                try db.run("UPDATE providers SET is_current = 0 WHERE app_type = ? AND id != ?", [appType, id])
            }
            try db.run(
                "INSERT INTO provider_endpoints (provider_id, app_type, url, added_at) VALUES (?, ?, ?, ?)",
                [id, appType, appType == "opencode" ? opencodeBaseURL(url) : url, now]
            )

            // 历史 bug 修复:不再 mutate 旧 provider 的 id 主键。
            // 旧实现把上一个 current 的 id 改成随机 UUID,意图是「retired 暂存 + 删除新 provider 时还原」,
            // 但 cc-switch 是独立进程、内存里缓存旧 id,看到 id 突变会认知错位(写回 DB 时或外键错乱)。
            // 新方案:仅靠 is_current=0 表达「非激活」,删除新 provider 时用「最近创建的同 app_type provider」兜底恢复。
            // CCAddResult.renamedFrom / renamedTo 保留字段(二进制兼容),值永远为 nil。
            let renamedFrom: String? = nil
            let renamedTo: String? = nil
            try db.exec("COMMIT")

            // opencode.json 是共享文件:被去重替换的旧 provider 条目要同步移除,避免孤儿
            if appType == "opencode", let old = dedupReplacedID {
                do { try clearOpencodeProvider(id: old) }
                catch { AppLog.warn("opencode.json 旧 provider 清理失败: \(error.localizedDescription)") }
            }

            var result = CCAddResult(providerID: id, providerName: name)
            if deferActivation {
                result.activationDeferred = true
                result.warnings.append(
                    "cc-switch 正在运行，已保留当前激活 provider；本次导入未修改 current 指针或 live 配置，请在 cc-switch 界面手动切换，或重启 cc-switch 后再切换"
                )
            }
            if appType == "codex" && !supportsResponses {
                result.warnings.append("该网关不支持 Responses API(codex 新版仅支持 responses 格式),codex 可能无法使用;建议将同 key 导入到 opencode")
            }
            result.renamedFrom = renamedFrom
            result.renamedTo = renamedTo

            if !deferActivation {
                do {
                    try updateSwitchSettings(id, for: appType)
                } catch {
                    result.warnings.append("switch settings 更新失败: \(error.localizedDescription)")
                }
            }

            if appType == "opencode" {
                // opencode 的「激活默认模型」不得落到图生/嵌入等非 chat 模型上(真实事故:
                // fal-ai/gpt-image-2 + nano-banana 等被 first 当默认)。优先取 chat 家族,
                // 次取非 non-chat;全 non-chat 则不设激活模型并警告(models 字典仍写全列表供手选)
                let activeModel = Core.preferredChatModel(opencodeModels)
                do {
                    try mergeOpencodeProvider(p, providerID: id, modelDict: opencodeDict, firstModel: activeModel)
                    result.directMode = true
                } catch {
                    result.warnings.append("opencode.json 更新失败: \(error.localizedDescription)")
                }
                if activeModel == nil && !opencodeModels.isEmpty {
                    result.warnings.append("所选模型全部为非 chat 模型(图生/嵌入/语音等),未设置激活模型;请在 opencode /model 手动选择对话模型")
                }
                return result
            }

            if appType == "codex" {
                if deferActivation { return result }
                let proxied = (try? String(contentsOfFile: Self.codexConfigPath, encoding: .utf8))
                    .flatMap { c -> Bool in
                        let custom = c.components(separatedBy: "[model_providers.custom]").dropFirst().first ?? ""
                        return custom.contains("PROXY_MANAGED") || custom.contains("127.0.0.1:15721")
                    } ?? false
                if proxied {
                    // cc-switch 接管中:不直写 config.toml,仅 DB + switch settings 由 cc-switch 应用
                    // (base_url 必须保持指向本地代理,转换链路才生效)
                    result.proxyMode = true
                } else {
                    do {
                        try mergeCodexConfig(p, models: models)
                        result.directMode = true
                    } catch {
                        result.warnings.append("codex config.toml 更新失败: \(error.localizedDescription)")
                    }
                }
                return result
            }

            if deferActivation { return result }

            // ═══ live 一致性写入(cc-switch 运行与否同策略)═══
            // 两类回写事故对称发生,根源都是「live 与 DB current 漂移」:
            // 事故一(旧守卫针对的):KeyDrop 写 live=新 env,而 cc-switch 内存 current 仍指
            //   旧 provider → cc-switch 在自身事件(UI 切换/启动)把 live 回写进旧 provider 行,
            //   整块覆盖其 url/key/models。当时修复:运行中不写 live,只写 DB。
            // 事故二(2026-09-25,sub.tidalrelay.com-0925-0826):DB-only 留下「DB current=新行,
            //   live=旧环境(用户此前把 Claude 直连到 CPA 127.0.0.1:8317)」的漂移窗口;用户在
            //   cc-switch 激活新 provider 时,cc-switch 按 DB is_current 选回写目标,把过期
            //   live 整块盖进新行 → 新 provider 的 baseURL/key 直接变成 CPA 的。实证:被换下
            //   的旧行在历次 cc-switch DB 备份中始终干净,被污染的只有 is_current=1 的新行。
            // 统一修复:无论 cc-switch 是否运行,导入即把 live 同步写成新 env,使
            //   live ≡ DB current —— 回写无论何时触发、命中哪一行,写回的都是该行自己的
            //   env,退化为 no-op,两类事故同时关死。
            // PROXY_MANAGED:cc-switch 本地代理接管中,live 不得直写(保持 15721 代理链路)。
            // 残余风险:极旧版 cc-switch 回写目标若脱离 DB current,由
            //   reconcileWithCCSwitch 的回写污染自愈(loopback+clientKey 签名)兜底。
            if let claude = readClaudeSettings() {
                let token = ((claude["env"] as? [String: Any])?["ANTHROPIC_AUTH_TOKEN"] as? String) ?? ""
                if token != "PROXY_MANAGED" {
                    do {
try mergeEnvIntoClaudeSettings(claudeEnv(for: p, models: models, proxy: proxy))
                        result.directMode = true
                    } catch {
                        result.warnings.append("Claude settings 更新失败: \(error.localizedDescription)")
                    }
                } else {
                    result.proxyMode = true
                }
            } else if !FileManager.default.fileExists(atPath: Self.claudeSettingsPath) {
                do {
                    try mergeEnvIntoClaudeSettings(claudeEnv(for: p, models: models, proxy: proxy))
                    result.directMode = true
                } catch {
                    result.warnings.append("Claude settings 写入失败: \(error.localizedDescription)")
                }
            } else {
                result.warnings.append("Claude settings 不是有效 JSON,为避免覆盖未修改")
            }
            return result
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - app type helpers

    static func supportedAppTypes() -> [String] { ["claude", "opencode", "codex"] }

    private func currentKey(_ appType: String) -> String {
        "currentProvider" + appType.prefix(1).uppercased() + appType.dropFirst()
    }

    private func claudeEnv(for p: ParsedKey, models: [String], proxy: String? = nil) -> [String: String] {
        var env: [String: String] = [
            "ANTHROPIC_AUTH_TOKEN": p.key ?? "",
            "ANTHROPIC_BASE_URL": p.url ?? ""
        ]
        if let proxy, !proxy.isEmpty {
            env["HTTPS_PROXY"] = proxy
            env["HTTP_PROXY"] = proxy
        }
        // 模型键只接受 claude 系模型。模型列表在 add(网关 ≤5 个模型全量导入)和
        // refresh(网关 /models 全量列表整体替换)两个场景都会混入 gpt 等异家族模型,
        // 盲取 models.first 会把 gpt 写进 Claude Code(真实事故)。
        // 找不到 claude 系模型时省略模型键:Claude Code 回退自身默认模型,
        // 且 mergeEnvIntoClaudeSettings 会清掉不在新 env 里的旧 ANTHROPIC_* 键,不会留残值
        let claudeModel = models.first(where: { !$0.isEmpty && Core.isClaudeModel($0) })
            ?? p.model.flatMap { (!$0.isEmpty && Core.isClaudeModel($0)) ? $0 : nil }
        if let claudeModel {
            let modelKeys = [
                "ANTHROPIC_MODEL", "ANTHROPIC_REASONING_MODEL",
                "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL_NAME",
                "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME",
                "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME",
                "ANTHROPIC_DEFAULT_FABLE_MODEL", "ANTHROPIC_DEFAULT_FABLE_MODEL_NAME",
                "CLAUDE_CODE_SUBAGENT_MODEL"
            ]
            for k in modelKeys { env[k] = claudeModel }
        }
        return env
    }

    private func claudeSettingsConfig(_ p: ParsedKey, models: [String], proxy: String? = nil) throws -> String {
        try jsonString(["env": claudeEnv(for: p, models: models, proxy: proxy)])
    }

    /// 计算 opencode 模型显示名的权威映射(modelKey -> {"name": displayName})。
    /// cc-switch DB settings_config 与 opencode.json 两个写入路径必须共用同一份映射。
    /// 真实反馈(dc403556, 2026-09-23):旧版无条件加随机后缀(z-ai/glm-5.3-04FD84DE),
    /// 用户复制后拿去中转站/其他客户端根本不认。v1.4.19 彻底移除后缀机制:
    /// 显示名恒等于 API 真名 —— claude 目标走 ANTHROPIC_*_MODEL env(真 id),
    /// opencode 的 /model 按 provider 命名空间天然消歧,后缀名从未解决过真问题。
    /// 历史随机名在下次写入本条目时自动迁移回真名。
    /// 调用方:add() / repairMissingProvider() / syncModelsAfterRefresh() 必须只算一次,把结果传给两个 writer。
    func opencodeModelDict(providerID: String, baseURL: String?, models: [String]) -> [String: Any] {
        var out: [String: Any] = [:]
        for m in models {
            out[m] = ["name": m]
        }
        return out
    }

    private func opencodeSettingsConfig(_ p: ParsedKey, modelDict: [String: Any]) throws -> String {
        let options: [String: Any] = [
            "baseURL": opencodeBaseURL(p.url ?? ""),
            "apiKey": p.key ?? "",
            "setCacheKey": true
        ]
        return try jsonString([
            "npm": "@ai-sdk/openai-compatible",
            "options": options,
            "models": modelDict
        ])
    }

    private func codexSettingsConfig(_ p: ParsedKey, models: [String], wireApi: String = "responses") throws -> String {
        try jsonString([
            "auth": ["OPENAI_API_KEY": p.key ?? ""],
            "config": codexConfigToml(p, models: models, wireApi: wireApi)
        ])
    }

    /// TOML 双引号字符串转义(模型名/key 可能含引号或反斜杠)。
    /// 换行/回车/制表符必须转义:裸换行写进基本字符串会让整个 config.toml 解析失败
    /// (codex 直接拒绝启动),而模型名/名称来自粘贴文本或 /models 列表,含换行并非不可能。
    static func tomlQuote(_ s: String) -> String {
        let e = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(e)\""
    }

    /// codex 激活模型:gpt 系优先。与 claudeEnv 同理,混合家族列表不得把
    /// claude 等异家族模型写成 codex 激活模型;nil 表示「不动模型行」
    static func resolveCodexModel(models: [String], parsedModel: String?) -> String? {
        models.first(where: { !$0.isEmpty && Core.isGptModel($0) })
            ?? parsedModel.flatMap { (!$0.isEmpty && Core.isGptModel($0)) ? $0 : nil }
    }

    private func codexConfigToml(_ p: ParsedKey, models: [String], wireApi: String = "responses") throws -> String {
        let url = codexBaseURL(p.url ?? "")
        let model = Self.resolveCodexModel(models: models, parsedModel: p.model)
        let path = Self.codexConfigPath
        if FileManager.default.fileExists(atPath: path),
           let content = try? String(contentsOfFile: path, encoding: .utf8) {
            var out: [String] = []
            var section = ""
            var customLines: [String]? = nil
            var hadCustom = false
            var hasAuthLine = false
            var hasBaseURL = false
            var hasWireAPI = false
            var hasBearer = false
            var modelSet = false
            var providerSet = false
            for ln in content.components(separatedBy: "\n") {
                let trimmed = ln.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                    if section == "model_providers.custom", let cl = customLines {
                        out.append(contentsOf: cl)
                        appendMissingCodexCustomKeys(&out, hasAuth: hasAuthLine, hasURL: hasBaseURL,
                                                     hasWire: hasWireAPI, hasBearer: hasBearer,
                                                     url: url, wireApi: wireApi, key: p.key ?? "")
                    }
                    customLines = nil
                    section = String(trimmed.dropFirst().dropLast())
                    if section == "model_providers.custom" {
                        customLines = []
                        hasAuthLine = false
                        hasBaseURL = false
                        hasWireAPI = false
                        hasBearer = false
                        hadCustom = true
                    }
                    out.append(ln)
                    continue
                }
                if section == "model_providers.custom" {
                    let key = trimmed.split(separator: "=", maxSplits: 1).first.map(String.init)?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                    switch key {
                    case "base_url": customLines?.append("base_url = \(Self.tomlQuote(url))"); hasBaseURL = true
                    case "wire_api": customLines?.append("wire_api = \(Self.tomlQuote(wireApi))"); hasWireAPI = true
                    case "name": customLines?.append("name = \"custom\"")
                    case "env_key": break
                    case "requires_openai_auth": customLines?.append("requires_openai_auth = true"); hasAuthLine = true
                    case "experimental_bearer_token": customLines?.append("experimental_bearer_token = \(Self.tomlQuote(p.key ?? ""))"); hasBearer = true
                    default: customLines?.append(ln)
                    }
                    continue
                }
                if section == "" {
                    // 顶层键按等号边界匹配:model="x"(无空格,合法 TOML)也算 model 行。
                    // 曾用 hasPrefix("model = ") 匹配,漏掉无空格写法 → 原行保留 + 下方补插,
                    // 文件出现两个 model 键,codex 启动即解析失败
                    let topKey = trimmed.contains("=")
                        ? trimmed.split(separator: "=", maxSplits: 1).first.map(String.init)?
                            .trimmingCharacters(in: .whitespaces)
                        : nil
                    if topKey == "model_provider" {
                        out.append("model_provider = \"custom\"")
                        providerSet = true
                        continue
                    }
                    if topKey == "model" {
                        if let m = model {
                            out.append("model = \(Self.tomlQuote(m))")
                        } else {
                            // 新列表无 gpt 系模型:保留原 model 行(旧 gpt 模型大概率仍可用),
                            // 绝不能把 claude 等异家族模型写进来
                            out.append(ln)
                        }
                        modelSet = true
                        continue
                    }
                    if topKey == "model_catalog_json" {
                        continue
                    }
                }
                out.append(ln)
            }
            if section == "model_providers.custom", let cl = customLines {
                out.append(contentsOf: cl)
                appendMissingCodexCustomKeys(&out, hasAuth: hasAuthLine, hasURL: hasBaseURL,
                                             hasWire: hasWireAPI, hasBearer: hasBearer,
                                             url: url, wireApi: wireApi, key: p.key ?? "")
            }
            if !providerSet {
                out.insert("model_provider = \"custom\"", at: 0)
            }
            if !modelSet, let m = model {
                out.insert("model = \(Self.tomlQuote(m))", at: providerSet ? 1 : 0)
            }
            if !hadCustom {
                out.append("")
                out.append("[model_providers.custom]")
                out.append("name = \"custom\"")
                out.append("wire_api = \(Self.tomlQuote(wireApi))")
                out.append("requires_openai_auth = true")
                out.append("base_url = \(Self.tomlQuote(url))")
                out.append("experimental_bearer_token = \(Self.tomlQuote(p.key ?? ""))")
            }
            return out.joined(separator: "\n")
        }
        // 全新模板:model 行仅在有 gpt 系模型时写入,否则留给 codex 内置默认
        var fresh = ["model_provider = \"custom\""]
        if let m = model { fresh.append("model = \(Self.tomlQuote(m))") }
        fresh.append(contentsOf: [
            "model_reasoning_effort = \"high\"",
            "",
            "[model_providers.custom]",
            "name = \"custom\"",
            "wire_api = \(Self.tomlQuote(wireApi))",
            "requires_openai_auth = true",
            "base_url = \(Self.tomlQuote(url))",
            "experimental_bearer_token = \(Self.tomlQuote(p.key ?? ""))"
        ])
        return fresh.joined(separator: "\n")
    }

    /// codex custom 段收尾:补写缺失的必填键。merge 只「存在才替换」,手写精简段
    /// (如只写 env_key)缺 base_url/wire_api/bearer 时新网关 URL/key 在 live 里永不生效,
    /// 而 DB settings_config 已是新值 —— 正是文件头不变量③要防的 DB/live 分叉
    private func appendMissingCodexCustomKeys(_ out: inout [String], hasAuth: Bool, hasURL: Bool,
                                              hasWire: Bool, hasBearer: Bool,
                                              url: String, wireApi: String, key: String) {
        if !hasAuth { out.append("requires_openai_auth = true") }
        if !hasURL { out.append("base_url = \(Self.tomlQuote(url))") }
        if !hasWire { out.append("wire_api = \(Self.tomlQuote(wireApi))") }
        if !hasBearer { out.append("experimental_bearer_token = \(Self.tomlQuote(key))") }
    }

    func mergeCodexConfig(_ p: ParsedKey, models: [String], wireApi: String = "responses") throws {
        let cfgPath = Self.codexConfigPath
        // 全程持锁:config.toml 是「读全文→改→整体覆盖写」,writeText/writeJSON 还共用
        // 固定临时名 <path>.keydrop-tmp,无锁下 app 与 CLI 并发导入会互相丢更新、
        // replaceItemAt 可能拿到对方已覆盖的 tmp 内容落盘(claude/opencode 同款约定)
        try FileLock.withLock(FileLock.lockPath(for: cfgPath)) {
            if FileManager.default.fileExists(atPath: cfgPath) {
                _ = try? FileManager.default.removeItem(atPath: cfgPath + ".bak")
                try? FileManager.default.copyItem(atPath: cfgPath, toPath: cfgPath + ".bak")
            }
            let written = try codexConfigToml(p, models: models, wireApi: wireApi)
            try writeText(written, to: cfgPath)
            if let back = try? String(contentsOfFile: cfgPath, encoding: .utf8) {
                // 回读比对必须用与写入一致的规范化值(codexBaseURL 补 /v1、tomlQuote 转义),
                // 否则 URL 不带 /v1 时必然误报「回读不一致」
                let key = p.key ?? ""
                let url = codexBaseURL(p.url ?? "")
                var issues: [String] = []
                if !back.contains("base_url = \(Self.tomlQuote(url))") { issues.append("base_url 回读不一致") }
                if !back.contains("experimental_bearer_token = \(Self.tomlQuote(key))") { issues.append("token 回读不一致") }
                // 与 codexConfigToml 同一解析:无 gpt 系模型时 model 行被保留原样,跳过校验
                let model = Self.resolveCodexModel(models: models, parsedModel: p.model)
                if let m = model, !back.contains("model = \(Self.tomlQuote(m))") { issues.append("model 回读不一致") }
                if !issues.isEmpty {
                    // 不再 throw:调用方(add)此刻 DB 事务已 COMMIT,throw 会制造
                    // 「DB 说成功、外层报失败」的分裂状态。重写一次 + warn,让结果收敛。
                    try writeText(written, to: cfgPath)
                    AppLog.warn("codex config 回读校验失败(\(issues.joined(separator: ", "))),已重写;请检查 \(cfgPath)")
                }
            }
            let authPath = Self.codexAuthPath
            if FileManager.default.fileExists(atPath: authPath) {
                _ = try? FileManager.default.removeItem(atPath: authPath + ".bak")
                try? FileManager.default.copyItem(atPath: authPath, toPath: authPath + ".bak")
            }
            try writeJSON(["OPENAI_API_KEY": p.key ?? ""], to: authPath)
            // auth.json 是纯凭据文件(只含 OPENAI_API_KEY),收紧到仅属主可读写。
            // writeJSON 走 replaceItemAt,会保留原文件权限 —— 若原文件是 0644(默认 umask),
            // 明文 key 会一直对同机其他用户可读。
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authPath)
        }
    }

    /// 删除 current provider 后,把 live 恢复为回退目标 fb 自己的 DB 配置。
    /// 真实事故(2026-09):旧实现 restoreCodexConfig() 把 config.toml.bak move 回 live ——
    /// .bak 是「上次写 live 前」的滚动全局快照,可能冻结着早已删除网关(hiyo)的配置;
    /// cc-switch 运行中 watch live 又把这份陈旧内容回写进它内存 current 的 DB 行,
    /// 先后污染了 de5.net 行(9-14)与 seekai.cc 行(9-17~9-18)。
    /// 正确语义:live = 回退目标自己的配置;cc-switch 运行中则完全不碰 live
    /// (由 cc-switch 按 DB current 自行切换,同 restoreLiveEnv 守卫)。
    private func restoreLiveFromProvider(_ providerID: String, db: DB) {
        guard !Self.ccSwitchRunning() else { return }
        guard let cfgStr = try? db.scalar(
            "SELECT settings_config FROM providers WHERE id = ? AND app_type = 'codex'",
            [providerID]
        ) ?? nil,
            let data = cfgStr.data(using: .utf8),
            let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            Logger.warn("codex live 恢复跳过: 回退目标 \(providerID.prefix(8)) settings_config 不可解析")
            return
        }
        let (url, key) = Self.extractResidentURLKey(cfg)
        guard let u = url, let k = key, !u.isEmpty, !k.isEmpty else {
            Logger.warn("codex live 恢复跳过: 回退目标 \(providerID.prefix(8)) 缺 URL/key")
            return
        }
        var p = ParsedKey()
        p.url = u
        p.key = k
        // model 从 config TOML 提取;非 gpt 系模型 codexConfigToml 会丢弃(交由 codex 默认),无害
        var models: [String] = []
        if let cfgToml = cfg["config"] as? String,
           let re = try? NSRegularExpression(pattern: #"^model\s*=\s*"([^"]*)""#, options: [.anchorsMatchLines]),
           let m = re.firstMatch(in: cfgToml, range: NSRange(cfgToml.startIndex..., in: cfgToml)),
           m.numberOfRanges > 1,
           let rng = Range(m.range(at: 1), in: cfgToml) {
            models = [String(cfgToml[rng])]
        }
        do {
            try mergeCodexConfig(p, models: models)
        } catch {
            Logger.warn("codex live 恢复失败: \(error.localizedDescription)")
        }
    }

    private func writeText(_ s: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tmp = url.appendingPathExtension("keydrop-tmp")
        try? FileManager.default.removeItem(at: tmp)
        try s.write(to: tmp, atomically: true, encoding: .utf8)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    /// (已废弃)旧版唯一后缀名生成器,v1.4.19 起显示名恒为 API 真名

    /// 复制用:模型显示名 = API 真名(opencode.json 里的历史随机名会在下次写入时迁移;
    /// 读取时若仍是旧后缀名,优先回退真名 —— 拿去任意客户端/中转站都能直接用)
    public static func copyModelName(for entry: HistoryEntry, model: String) -> String {
        return model
    }

    /// 找出该条目对应的模型在 opencode.json 中实际归属的 provider key
    static func opencodeProviderKey(for entry: HistoryEntry, model: String) -> String? {
        let path = opencodeConfigPath
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = obj["provider"] as? [String: Any] else {
            return nil
        }
        if entry.targets.contains(where: { $0.hasPrefix("ccswitch-opencode") || $0.hasPrefix("ccswitch-codex") }),
           let pid = entry.ccProviderID,
           providers[pid] != nil {
            return pid
        }
        let entryHost = URL(string: entry.url ?? "")?.host?.lowercased()
        guard let entryHost else { return nil }
        for (key, raw) in providers {
            guard let pd = raw as? [String: Any],
                  let opts = pd["options"] as? [String: Any],
                  let base = opts["baseURL"] as? String,
                  let baseHost = URL(string: base)?.host?.lowercased(),
                  baseHost == entryHost else { continue }
            return key
        }
        return nil
    }

    static var opencodeConfigPath: String {
        ProcessInfo.processInfo.environment["KEYDROP_OPENCODE_CONFIG"]
            ?? (NSHomeDirectory() + "/.config/opencode/opencode.json")
    }

    private func codexBaseURL(_ url: String) -> String {
        let u = url.hasSuffix("/") ? String(url.dropLast()) : url
        if u.hasSuffix("/v1") || u.hasSuffix("/api") { return u }
        return u + "/v1"
    }

    private func opencodeBaseURL(_ url: String) -> String {
        let u = url.hasSuffix("/") ? String(url.dropLast()) : url
        if u.hasSuffix("/v1") || u.hasSuffix("/api") { return u }
        return u + "/v1"
    }

    /// endpoint 去重比较用:去尾斜杠,/chat/completions 归一到 /v1
    private func normalizeEndpointURL(_ url: String) -> String {
        let u = url.hasSuffix("/") ? String(url.dropLast()) : url
        if u.hasSuffix("/chat/completions") { return String(u.dropLast("/chat/completions".count)) + "/v1" }
        if u.hasSuffix("/v1") || u.hasSuffix("/api") { return u }
        return u + "/v1"
    }

    /// 从 cc-switch providers.settings_config 提取该 provider 的 API key,
    /// 供「同 URL 不同 key 共存」去重判定。解析失败(用户手工改过的非常规结构)
    /// 返回 nil:与任何 key 都不相等 → 视为不同凭据 → 保留旧 provider,不误删
    static func providerAPIKey(from settingsConfig: String, appType: String) -> String? {
        guard let data = settingsConfig.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        switch appType {
        case "opencode":
            return (obj["options"] as? [String: Any])?["apiKey"] as? String
        case "codex":
            return (obj["auth"] as? [String: Any])?["OPENAI_API_KEY"] as? String
        default:
            let env = obj["env"] as? [String: Any]
            return env?["ANTHROPIC_AUTH_TOKEN"] as? String
        }
    }

    func mergeOpencodeProvider(_ p: ParsedKey, providerID: String, modelDict: [String: Any], firstModel: String?) throws {
        let path = Self.opencodeConfigPath
        // flock 包住「读→改→写」:CLI 与菜单栏并发写 opencode.json 时,
        // 后写者会用旧读出的全文覆盖掉先写者刚写入的 provider 条目
        try FileLock.withLock(FileLock.lockPath(for: path)) {
            try mergeOpencodeProviderLocked(p, providerID: providerID, path: path, modelDict: modelDict, firstModel: firstModel)
        }
    }

    private func mergeOpencodeProviderLocked(_ p: ParsedKey, providerID: String, path: String, modelDict: [String: Any], firstModel: String?) throws {
        if FileManager.default.fileExists(atPath: path) {
            _ = try? FileManager.default.removeItem(atPath: path + ".bak")
            try? FileManager.default.copyItem(atPath: path, toPath: path + ".bak")
        }
        var obj = try loadJSONForWrite(path)
        var providers = (obj["provider"] as? [String: Any]) ?? [:]
        var pd: [String: Any] = [
            "npm": "@ai-sdk/openai-compatible",
            "options": [
                "baseURL": opencodeBaseURL(p.url ?? ""),
                "apiKey": p.key ?? "",
                "setCacheKey": true
            ]
        ]
        if !modelDict.isEmpty {
            pd["models"] = modelDict
        }
        providers[providerID] = pd
        providers.removeValue(forKey: "KeyDrop")
        obj["provider"] = providers
        if let first = firstModel {
            obj["model"] = "\(providerID)/\(first)"
        }
        try writeJSON(obj, to: path)
    }

    // MARK: - self-heal

    public func repairMissingProvider(entry: HistoryEntry) throws -> Bool {
        guard let pid = entry.ccProviderID, entry.status == "active",
              entry.targets.contains(where: { $0.hasPrefix("ccswitch") }),
              let key = entry.key, !key.isEmpty,
              let url = entry.url, !url.isEmpty
        else { return false }
        let appType = entry.targets.first(where: { $0.hasPrefix("ccswitch-") })
            .map { String($0.dropFirst("ccswitch-".count)) } ?? "claude"
        try Self.ensureDB()
        let db = try DB(path: Self.dbPath)
        let existing = try db.scalar("SELECT 1 FROM providers WHERE id=? AND app_type=?", [pid, appType])
        if existing != nil { return false }

        var p = ParsedKey()
        p.key = key
        p.url = url
        p.model = entry.model
        p.name = entry.name
        let models = entry.models ?? (entry.model.map { [$0] } ?? [])
        let name = (entry.name?.isEmpty == false ? entry.name! : defaultName(for: url))
        let wireApi = "responses"

        let opencodeDict = opencodeModelDict(providerID: pid, baseURL: url, models: models)

        let settingsConfig: String
        if appType == "opencode" {
            settingsConfig = try opencodeSettingsConfig(p, modelDict: opencodeDict)
        } else if appType == "codex" {
            settingsConfig = try codexSettingsConfig(p, models: models, wireApi: wireApi)
        } else {
            settingsConfig = try jsonString(["env": claudeEnv(for: p, models: models)])
        }
        let currentID = readSwitchSettings()?[currentKey(appType)] as? String
        var promote = false
        if let cid = currentID, !cid.isEmpty {
            let alive = try db.scalar("SELECT 1 FROM providers WHERE id=? AND app_type=?", [cid, appType])
            promote = (alive == nil)
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // 网络探测只对 codex 有意义(apiFormat 只写入 codex 的 meta);
        // 不加守卫时 self-heal 批量修复 claude/opencode 条目会逐个发网络请求,
        // 离线场景下每个都要等超时,整个修复流程卡死数分钟
        let apiFormat = appType == "codex" && entry.isProbeEnabled
            ? (APITester.supportsResponsesAPI(base: url, key: key, proxy: nil) ? "openai_responses" : "openai_chat")
            : "openai_responses"
        let meta = appType == "codex"
            ? "{\"commonConfigEnabled\":false,\"endpointAutoSelect\":true,\"apiFormat\":\"\(apiFormat)\"}"
            : "{}"
        // 事务包住两条 INSERT + 可选 demote:repair 此前是无事务裸写,provider 插成功、
        // endpoint 插失败会留下「无 endpoint 行的 provider」——URL 去重查不到它,
        // 且重试在 existing!=nil 处短路,永远补不上。
        // promote 时还必须像 add() 一样把他行 is_current 归零:settings 指针失效但
        // DB 里另一 provider 仍标 current 的场景下,不 demote 会造出双 current
        try db.exec("BEGIN IMMEDIATE")
        do {
            if promote {
                try db.run("UPDATE providers SET is_current = 0 WHERE app_type = ? AND id != ?", [appType, pid])
            }
            try db.run(
                "INSERT INTO providers (id, app_type, name, settings_config, created_at, meta, is_current) VALUES (?,?,?,?,?,?,?)",
                [pid, appType, name, settingsConfig, now, meta, promote ? 1 : 0]
            )
            // endpoint 行与 add() 对齐:cc-switch 界面展示 URL、后续按 URL 去重都依赖它
            try db.run(
                "INSERT INTO provider_endpoints (provider_id, app_type, url, added_at) VALUES (?, ?, ?, ?)",
                [pid, appType, appType == "opencode" ? opencodeBaseURL(url) : url, now]
            )
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
        if promote {
            try updateSwitchSettings(pid, for: appType)
        }
        // opencode 是共享文件:add()/syncModelsAfterRefresh() 都双写 DB + opencode.json,
        // 重导入若只写 DB,opencode.json 里仍没有该 provider,opencode 看不到这条渠道。
        // 仅当确实重建了当前 provider 时才需要,和 add() 一样 best-effort(失败不阻断 reimport)。
        if appType == "opencode" {
            do {
                try mergeOpencodeProvider(p, providerID: pid, modelDict: opencodeDict, firstModel: Core.preferredChatModel(models))
            } catch {
                AppLog.warn("reimport opencode.json 写入失败: \(error.localizedDescription)")
            }
        }
        return true
    }

    // MARK: - remove

    func remove(providerID: String, renamedFrom: String?, renamedTo: String?, appType: String = "claude") throws -> String {
        try Self.ensureDB()
        let db = try DB(path: Self.dbPath)
        // COMMIT 之后任何附属文件(settings/opencode.json/codex备份)写入失败都只降级为
        // 警告附在返回消息里,不再 throw:此刻事务已提交、DB 已删干净,
        // 抛错会让调用方(Core.delete)误判"删除失败",制造历史↔DB 账目不一致。
        var warnings: [String] = []
        func warn(_ e: Error) { warnings.append(e.localizedDescription) }
        try db.exec("BEGIN IMMEDIATE")
        do {
            let wasCurrent = (try db.scalar(
                "SELECT is_current FROM providers WHERE id = ? AND app_type = ?",
                [providerID, appType]
            )) == "1"
            // 只有会动到激活状态的删除才需要拦:删 current 时下面要扶下一条兜底、重写
            // settings.json 与 live,而运行中的 cc-switch 把 settings.json 缓在进程里,
            // 一改就分叉(真实事故 2026-09)。非 current 只 DELETE 两行 DB,不碰 current
            // 也不碰 live;早先守卫放在读 is_current 之前,把这种也一起禁了 —— 用户连一条
            // 用不上的废 provider 都删不掉(真实卡死 c30beaa0:刷新失败 + 删除被拦,两头堵)
            if wasCurrent && Self.ccSwitchStateMayBeStale() && (appType == "claude" || appType == "codex") {
                throw WriterError.currentMutationBlocked(
                    "cc-switch 正在运行，且这条正是它当前激活的 provider；为避免界面、DB 与 live 配置分叉，请先在 cc-switch 中切换其他 provider 或退出 cc-switch 后再删除"
                )
            }
            if appType == "opencode" || appType == "codex" {
                try db.run("DELETE FROM provider_endpoints WHERE provider_id = ?", [providerID])
                try db.run("DELETE FROM providers WHERE id = ? AND app_type = ?", [providerID, appType])
                if wasCurrent {
                    guard let fb = try db.scalar(
                        "SELECT id FROM providers WHERE app_type = ? ORDER BY created_at DESC LIMIT 1",
                        [appType]
                    ) else {
                        try db.exec("COMMIT")
                        do { try updateSwitchSettings(nil, for: appType) } catch { warn(error) }
                        do { try clearOpencodeProvider(id: providerID) } catch { warn(error) }
                        // 修复(真实事故 2026-09,hiyo 覆盖 seekai/de5 行):不再用 .bak 复活陈旧
                        // live。删除唯一的 provider 后 live 指向已删网关属预期状态,由用户自行
                        // 切换;cc-switch 运行中更不可碰 live(其回写会写进已悬空的 current 行)
                        warnings.append("已无其他 \(appType) provider,live 配置保留原样(可能指向已删除的网关)")
                        return joinDeleteMsg("已删除,并清除当前设置", warnings)
                    }
                    try db.run("UPDATE providers SET is_current = 0 WHERE app_type = ?", [appType])
                    try db.run("UPDATE providers SET is_current = 1 WHERE id = ? AND app_type = ?", [fb, appType])
                    try db.exec("COMMIT")
                    do { try updateSwitchSettings(fb, for: appType) } catch { warn(error) }
                    do { try clearOpencodeProvider(id: providerID) } catch { warn(error) }
                    restoreLiveFromProvider(fb, db: db)
                    return joinDeleteMsg("已删除,回退到最近 provider(\(fb.prefix(8))…)", warnings)
                }
                try db.exec("COMMIT")
                do { try clearOpencodeProvider(id: providerID) } catch { warn(error) }
                // 修复(真实事故 2026-09):非 current 删除时 current 未变,live 不得被
                // restoreCodexConfig() 的 .bak(滚动陈旧快照)覆盖 —— 那会把早已删除
                // 网关的配置写回 live,再被运行中的 cc-switch 回写进 current 行
                return joinDeleteMsg("已删除", warnings)
            }

            // Claude 分支:历史 renamedFrom/renamedTo 机制已废弃(参见 add() 注释),
            // 即便调用方传了值也忽略,统一走「最近创建的同 app_type provider 兜底恢复」。
            _ = renamedFrom
            _ = renamedTo

            try db.run("DELETE FROM provider_endpoints WHERE provider_id = ?", [providerID])
            try db.run("DELETE FROM providers WHERE id = ? AND app_type = 'claude'", [providerID])

            if wasCurrent {
                let fallback = try db.scalar(
                    "SELECT id FROM providers WHERE app_type = 'claude' ORDER BY created_at DESC LIMIT 1",
                    []
                )
                if let fb = fallback {
                    try db.run("UPDATE providers SET is_current = 0 WHERE app_type = 'claude'")
                    try db.run("UPDATE providers SET is_current = 1 WHERE id = ? AND app_type = 'claude'", [fb])
                    try db.exec("COMMIT")
                    do { try updateSwitchSettings(fb, for: "claude") } catch { warn(error) }
                    restoreLiveEnv(providerID: fb, db: db)
                    return joinDeleteMsg("已删除,回退到最近 provider(\(fb.prefix(8))…)", warnings)
                }
            }
            try db.exec("COMMIT")
            if wasCurrent {
                do {
                    try updateSwitchSettings(nil, for: "claude")
                    try clearLiveEnv()
                } catch {
                    warn(error)
                }
                return joinDeleteMsg("已删除", warnings)
            }
            return joinDeleteMsg("已删除", warnings)
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    /// 拼接删除结果消息与 COMMIT 后产生的降级警告
    private func joinDeleteMsg(_ base: String, _ warnings: [String]) -> String {
        guard !warnings.isEmpty else { return base }
        return base + "\n⚠ " + warnings.joined(separator: "; ")
    }

    /// 兜底删除:仅凭 provider ID 删除(不依赖历史 targets 标记)
    func removeProviderByID(_ providerID: String) throws -> [String] {
        try Self.ensureDB()
        let db = try DB(path: Self.dbPath)
        let rows = try db.query("SELECT DISTINCT app_type FROM providers WHERE id = ?", [providerID])
        var out: [String] = []
        for r in rows {
            guard let at = r[0] else { continue }
            let msg = try remove(providerID: providerID, renamedFrom: nil, renamedTo: nil, appType: at)
            out.append("\(at): \(msg)")
        }
        return out
    }

    /// 兜底删除:按 URL 主机名匹配 settings_config / website_url 里的 provider 并删除
    func removeByHost(_ urlString: String) throws -> [String] {
        try Self.ensureDB()
        let db = try DB(path: Self.dbPath)
        guard let host = URL(string: urlString)?.host?.lowercased() else { return [] }
        let rows = try db.query(
            "SELECT id, app_type, name, settings_config, website_url FROM providers", []
        )
        var out: [String] = []
        for r in rows {
            guard let id = r[0], let at = r[1] else { continue }
            let name = r[2] ?? ""
            let cfg = r[3] ?? ""
            let web = r[4] ?? ""
            if hosts(in: cfg).contains(host) || hosts(in: web).contains(host) {
                let msg = try remove(providerID: id, renamedFrom: nil, renamedTo: nil, appType: at)
                out.append("\(name.isEmpty ? String(id.prefix(8)) : name)[\(at)]: \(msg)")
            }
        }
        return out
    }

    private func hosts(in s: String) -> Set<String> {
        guard let re = try? NSRegularExpression(pattern: #"https?://([^/\s"']+)"#) else { return [] }
        let ns = s as NSString
        var out = Set<String>()
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: m.range(at: 1))
            let host = raw.components(separatedBy: ":").first?.lowercased() ?? raw.lowercased()
            out.insert(host)
        }
        return out
    }

    private func restoreLiveEnv(providerID: String, db: DB) {
        // cc-switch 运行时由其独占 live,KeyDrop 不染指(同 add() 的事故修复理由)
        guard !Self.ccSwitchRunning() else { return }
        if let claude = readClaudeSettings() {
            let token = ((claude["env"] as? [String: Any])?["ANTHROPIC_AUTH_TOKEN"] as? String) ?? ""
            guard token != "PROXY_MANAGED" else { return }
        } else { return }
        guard let cfgStr = try? db.scalar(
            "SELECT settings_config FROM providers WHERE id = ? AND app_type = 'claude'",
            [providerID]
        ) ?? nil,
            let data = cfgStr.data(using: .utf8),
            let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let envObject = cfg["env"] as? [String: Any]
        else { return }
        let env = envObject.compactMapValues { $0 as? String }
        do {
            try mergeEnvIntoClaudeSettings(env)
        } catch {
            Logger.warn("Claude settings 恢复失败: \(error.localizedDescription)")
        }
    }

    // MARK: - helpers

    /// 检查 cc-switch 中是否仍存在该 provider(ID + app_type)。
    /// DB 不可用时返回 true(保守:不误标孤儿)。
    public func providerExists(id: String, appType: String) -> Bool {
        guard FileManager.default.fileExists(atPath: Self.dbPath),
              let db = try? DB(path: Self.dbPath)
        else { return true }
        let found = try? db.scalar(
            "SELECT 1 FROM providers WHERE id = ? AND app_type = ?",
            [id, appType]
        )
        return found != nil
    }

    // MARK: - CPA 常驻入口(被动同步)

    /// cc-switch 的 pi/openclaw/hermes 类型:settings_config 为直连 JSON(baseUrl/apiKey/models 平铺),
    /// 现场样本约定:无 provider_endpoints 行、全部 is_current=0(激活态由别处管理)。
    ///
    /// 【安全铁律】用户手写行绝不覆盖:这些工具的 cc-switch 行常是用户精配的
    /// (openclaw/cpa、hermes/Local-8317,模型列表被 openclaw.json 等按名引用)——
    /// 曾整行覆盖过用户 openclaw 的 shangtang 模型(已回滚)。规则:
    /// ① 存在同端点的非托管行(用户手写)→ 不碰、也不另建重复行;
    /// ② KeyDrop 自己的托管行(固定 id keydrop-cpa-<type>)→ 原地更新,模型刷新能同步进去
    /// 格式依据本机真实行样本;不碰 is_current。
    public static func cpaResidentID(appType: String) -> String { "keydrop-cpa-\(appType)" }

    public func syncCPAResidentNative(appType: String, baseURL: String, clientKey: String, models: [String]) throws -> String {
        guard !models.isEmpty else { return "跳过(CPA 模型列表未获取)" }
        let urlV1 = baseURL.hasSuffix("/v1") ? baseURL : baseURL + "/v1"
        try Self.ensureDB()
        let db = try DB(path: Self.dbPath)
        let hostedID = Self.cpaResidentID(appType: appType)
        let rows = try db.query(
            "SELECT id, settings_config FROM providers WHERE app_type=?", [appType])
        var hostedExists = false
        for row in rows {
            guard row.count > 1, let pid = row[0], let sc = row[1] else { continue }
            if pid == hostedID { hostedExists = true; continue }
            // 非托管行:用户手写。同端点存在则整次同步跳过(不覆盖、不另建)
            guard let data = sc.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let u = Self.extractResidentURLKey(obj).url
            else { continue }
            if Self.normalizeHostForResident(u) == Self.normalizeHostForResident(urlV1) {
                return "cc-switch-\(appType) 已有你手写的该端点配置,KeyDrop 不覆盖也不另建(模型更新请在该工具原生配置维护)"
            }
        }
        let settingsConfig: String
        switch appType {
        case "pi":
            settingsConfig = try jsonString([
                "name": residentName(for: baseURL), "baseUrl": urlV1,
                "api": "openai-completions", "apiKey": clientKey,
                "compat": ["supportsDeveloperRole": false, "supportsReasoningEffort": false],
                "models": models.map { ["id": $0, "name": $0] } as [[String: String]],
            ])
        case "openclaw":
            let ms: [[String: Any]] = models.map { m in
                ["id": m, "name": m, "api": "openai-completions",
                 "cost": ["input": 0.0, "output": 0.0, "cacheWrite": 0.0, "cacheRead": 0.0],
                 "contextWindow": 200_000, "maxTokens": 8192, "input": ["text"]]
            }
            settingsConfig = try jsonString([
                "baseUrl": urlV1, "apiKey": clientKey,
                "api": "openai-completions", "models": ms,
            ])
        case "hermes":
            settingsConfig = try jsonString([
                "name": residentName(for: baseURL), "base_url": urlV1, "api_key": clientKey,
                "model": Core.preferredChatModel(models) ?? models[0],
                "_cc_source": "custom_providers",
            ])
        default:
            throw WriterError.file("syncCPAResidentNative 不支持类型 \(appType)")
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if hostedExists {
            try db.run(
                "UPDATE providers SET settings_config = ? WHERE id = ? AND app_type = ?",
                [settingsConfig, hostedID, appType]
            )
            return "已更新(KeyDrop 托管行)"
        }
        try db.exec("BEGIN IMMEDIATE")
        do {
            try db.run(
                "INSERT INTO providers (id, app_type, name, settings_config, created_at, meta, is_current) VALUES (?,?,?,?,?,?,0)",
                [hostedID, appType, residentName(for: baseURL), settingsConfig, now, "{}"]
            )
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
        return "已新建(KeyDrop 托管,未激活)"
    }

    /// 从任意类型 settings_config 提取 (URL, key),覆盖全部已知存放:
    /// 顶层 baseUrl(pi/openclaw)/base_url(hermes)、options.baseURL/apiKey(opencode)、
    /// env.ANTHROPIC_BASE_URL/AUTH_TOKEN(claude)、config TOML base_url + auth.OPENAI_API_KEY(codex)。
    /// 统一供 upsert/remove 匹配,避免某类型漏检导致删不掉重复建
    static func extractResidentURLKey(_ obj: [String: Any]) -> (url: String?, key: String?) {
        let opts = obj["options"] as? [String: Any]
        let env = obj["env"] as? [String: Any]
        var url = (obj["baseUrl"] as? String) ?? (obj["base_url"] as? String)
            ?? (opts?["baseURL"] as? String) ?? (env?["ANTHROPIC_BASE_URL"] as? String)
        var key = (obj["apiKey"] as? String) ?? (obj["api_key"] as? String)
            ?? (opts?["apiKey"] as? String) ?? (env?["ANTHROPIC_AUTH_TOKEN"] as? String)
        if key == nil { key = (obj["auth"] as? [String: Any])?["OPENAI_API_KEY"] as? String }
        // codex 的 base_url 藏在 config(TOML 字符串)里:base_url = "..."
        if url == nil, let cfg = obj["config"] as? String,
           let re = try? NSRegularExpression(pattern: #"base_url\s*=\s*"([^"]*)""#) {
            let ns = cfg as NSString
            if let m = re.firstMatch(in: cfg, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 {
                url = ns.substring(with: m.range(at: 1))
            }
        }
        return (url, key)
    }

    private func residentNativeKeyField(appType: String) -> String {
        appType == "hermes" ? "api_key" : "apiKey"
    }

    /// 判断一行 settings_config 是否指向同一 CPA 端点+凭据。
    /// 覆盖三种存放:顶层 baseUrl(pi/openclaw)、顶层 base_url(hermes)、
    /// options.baseURL(opencode)。localhost 与 127.0.0.1 归一,避免用户手写的
    /// localhost:8317 被当成不同端点重复建;尾 /v1 归一
    static func residentMatches(_ obj: [String: Any], urlV1: String, clientKey: String, keyField: String) -> Bool {
        let opts = obj["options"] as? [String: Any]
        let rawURL = (obj["baseUrl"] as? String) ?? (obj["base_url"] as? String) ?? (opts?["baseURL"] as? String)
        let rawKey = (obj[keyField] as? String) ?? (opts?["apiKey"] as? String)
        guard let u = rawURL, let k = rawKey, k == clientKey else { return false }
        return normalizeHostForResident(u) == normalizeHostForResident(urlV1)
    }

    private static func normalizeHostForResident(_ url: String) -> String {
        var s = url.hasSuffix("/") ? String(url.dropLast()) : url
        // 与 normalizeEndpointURL 同口径:/chat/completions 结尾也先归一成 /v1,
        // 否则以 /chat/completions 结尾的手写行判不出「同一端点」,重复建行/误判用户手配
        if s.hasSuffix("/chat/completions") { s = String(s.dropLast("/chat/completions".count)) + "/v1" }
        if s.hasSuffix("/v1") { s = String(s.dropLast(3)) }
        s = s.replacingOccurrences(of: "://localhost", with: "://127.0.0.1")
        return s
    }

    /// 该 app_type 在 cc-switch 中已有任何 provider 行 = 用户在用这个工具类型
    public func typeInUse(_ appType: String) -> Bool {
        guard FileManager.default.fileExists(atPath: Self.dbPath),
              let db = try? DB(path: Self.dbPath) else { return false }
        let n = (try? db.scalar("SELECT count(*) FROM providers WHERE app_type = ?", [appType])) ?? "0"
        return n != "0"
    }

    /// 被动移除某 app_type 的 CPA 常驻入口(匹配规范化 URL + 客户端 key)。
    /// 幂等:不存在返回 ""。仅删非激活行;若竟被用户激活(is_current=1)则不动,
    /// 返回提示由用户先在 cc-switch 切换 —— 删活跃 provider 会连带回退激活态,越权
    public func removeCPAResident(appType: String, baseURL: String, clientKey: String) throws -> String {
        guard FileManager.default.fileExists(atPath: Self.dbPath),
              let db = try? DB(path: Self.dbPath)
        else { return "" }
        // 匹配统一走 extractResidentURLKey:覆盖顶层 baseUrl/base_url、opencode options、
        // claude env.ANTHROPIC_*、codex config(TOML)内 base_url + auth key。
        // 曾只查顶层导致 claude/codex 误建行删不掉(迁移清理失效)
        let urlV1 = baseURL.hasSuffix("/v1") ? baseURL : baseURL + "/v1"
        func rowMatches(_ obj: [String: Any]) -> Bool {
            let (u, k) = Self.extractResidentURLKey(obj)
            guard let u, let k, k == clientKey else { return false }
            return Self.normalizeHostForResident(u) == Self.normalizeHostForResident(urlV1)
        }
        let rows = try db.query(
            "SELECT id, settings_config, is_current FROM providers WHERE app_type=?", [appType])
        for row in rows {
            guard row.count > 2, let pid = row[0], let sc = row[1],
                  let data = sc.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  rowMatches(obj)
            else { continue }
            if row[2] == "1" {
                return "cc-switch-\(appType) 的 CPA 入口当前处于激活态,未自动移除(请在 cc-switch 切到其他 provider 后重试)"
            }
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.run("DELETE FROM provider_endpoints WHERE provider_id = ?", [pid])
                try db.run("DELETE FROM providers WHERE id = ? AND app_type = ?", [pid, appType])
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
            if appType == "opencode" {
                do { try clearOpencodeProvider(id: pid) }
                catch { AppLog.warn("opencode.json CPA 条目清理失败: \(error.localizedDescription)") }
            }
            return "已移除 cc-switch-\(appType) 的 CPA 常驻入口"
        }
        return ""
    }

    /// 把 CPA 固定端点被动 upsert 到指定 app_type 的 cc-switch DB:
    /// 匹配「endpoint 规范化 URL + settings_config 内 key」的既有 provider → 原地更新
    /// settings_config(不重复建);没有则新建 is_current=0。
    /// 绝不:改 is_current / 动 switch settings / claude-codex 未激活时写 live 单文件
    /// (那两类是单 provider 环境,覆盖会把用户当前配置的网关悄悄换成 CPA)。
    /// opencode 是共享文件:未激活也同步 provider+models,用户在 /model 直接选新模型,
    /// firstModel 仅当该 provider 恰好当前激活时才设(不抢激活)。
    /// models 为空视为「CPA 未响应,未获取」,直接跳过,绝不把已有列表清空。
    @discardableResult
    public func syncCPAResident(appType: String, baseURL: String, clientKey: String, models: [String]) throws -> String {
        guard !models.isEmpty else { return "跳过(CPA 模型列表未获取)" }
        try Self.ensureDB()
        let db = try DB(path: Self.dbPath)
        let normURL = normalizeEndpointURL(baseURL)
        var p = ParsedKey()
        p.url = baseURL
        p.key = clientKey

        // 既有匹配:所有候选里找 URL+key 双一致的第一个。
        // 非 KeyDrop 托管行(meta 无 keydrop 标记且非 hostedID)即使 URL+key 双一致
        // 也跳过:那是用户手写的同端点配置,整行覆盖曾抹掉用户手选的模型
        // (真实事故,与 syncCPAResidentNative 的铁律同源)
        let rows = try db.query(
            "SELECT p.id, e.url, p.settings_config, p.meta FROM providers p JOIN provider_endpoints e ON p.id=e.provider_id WHERE p.app_type=?",
            [appType]
        )
        var existingID: String? = nil
        let hostedID = Self.cpaResidentID(appType: appType)
        for row in rows {
            guard row.count > 3, let pid = row[0], let u = row[1],
                  normalizeEndpointURL(u) == normURL,
                  Self.providerAPIKey(from: row[2] ?? "", appType: appType) == clientKey
            else { continue }
            if pid != hostedID, !(row[3]?.contains("keydrop") ?? false) {
                AppLog.warn("CPA 常驻(\(appType)): 同端点存在用户手写行(\(pid.prefix(8))),跳过不覆盖")
                return "已跳过(存在用户手写的同端点配置,不覆盖)"
            }
            existingID = pid
            break
        }

        let id = existingID ?? UUID().uuidString.lowercased()
        let opencodeDict = opencodeModelDict(providerID: id, baseURL: baseURL, models: models)
        let settingsConfig: String
        if appType == "opencode" {
            settingsConfig = try opencodeSettingsConfig(p, modelDict: opencodeDict)
        } else if appType == "codex" {
            settingsConfig = try codexSettingsConfig(p, models: models, wireApi: "responses")
        } else {
            settingsConfig = try jsonString(["env": claudeEnv(for: p, models: models)])
        }

        if let existing = existingID {
            try db.run(
                "UPDATE providers SET settings_config = ? WHERE id = ? AND app_type = ?",
                [settingsConfig, existing, appType]
            )
            let isCurrent = (try? db.scalar(
                "SELECT is_current FROM providers WHERE id = ? AND app_type = ?",
                [existing, appType]
            )) == "1"
            if appType == "opencode" {
                try mergeOpencodeProvider(p, providerID: existing, modelDict: opencodeDict,
                                          firstModel: isCurrent ? Core.preferredChatModel(models) : nil)
            } else if isCurrent {
                try syncResidentLive(appType: appType, p: p, models: models)
            }
            return "已更新"
        }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // meta 打 keydrop 标记:二次同步凭此识别托管行(无标记的同端点行
        // 是用户手写的,绝不覆盖 —— 与 native 路径铁律同源)
        let meta = (appType == "codex"
            ? "{\"commonConfigEnabled\":false,\"endpointAutoSelect\":true,\"apiFormat\":\"openai_responses\",\"keydrop\":{\"origin\":\"cpa-resident\"}}"
            : "{\"keydrop\":{\"origin\":\"cpa-resident\"}}")
        try db.exec("BEGIN IMMEDIATE")
        do {
            // is_current=0:被动入口不抢激活;sort_index NULL:不打扰用户在 cc-switch 里的手动排序
            try db.run(
                "INSERT INTO providers (id, app_type, name, settings_config, created_at, meta, is_current) VALUES (?,?,?,?,?,?,0)",
                [id, appType, residentName(for: baseURL), settingsConfig, now, meta]
            )
            try db.run(
                "INSERT INTO provider_endpoints (provider_id, app_type, url, added_at) VALUES (?, ?, ?, ?)",
                [id, appType, appType == "opencode" ? opencodeBaseURL(baseURL) : baseURL, now]
            )
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
        if appType == "opencode" {
            try mergeOpencodeProvider(p, providerID: id, modelDict: opencodeDict, firstModel: nil)
        }
        return "已新建(未激活)"
    }

    /// 被动入口恰好是当前激活 provider 时,新模型列表同步进 live 配置,
    /// 守卫口径与 syncModelsAfterRefresh 一致(代理托管态/ cc-switch 运行中不直写)
    private func syncResidentLive(appType: String, p: ParsedKey, models: [String]) throws {
        switch appType {
        case "codex":
            let proxied = (try? String(contentsOfFile: Self.codexConfigPath, encoding: .utf8))
                .flatMap { c -> Bool in
                    let custom = c.components(separatedBy: "[model_providers.custom]").dropFirst().first ?? ""
                    return custom.contains("PROXY_MANAGED") || custom.contains("127.0.0.1:15721")
                } ?? false
            if !proxied { try mergeCodexConfig(p, models: models, wireApi: "responses") }
        default:
            guard !Self.ccSwitchRunning() else { return }
            try mergeEnvIntoClaudeSettings(claudeEnv(for: p, models: models))
        }
    }

    private func residentName(for baseURL: String) -> String {
        let host = baseURL.replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
        return "CPA·\(host)"
    }

    /// 刷新模型后同步 cc-switch:总是更新 DB settings_config(切换回该 provider 时用新列表),
    /// 仅当该 provider 是当前激活时同步真实配置文件,避免覆盖其他 provider 的环境。
    public func syncModelsAfterRefresh(
        _ p: ParsedKey, providerID: String, appType: String, models: [String], proxy: String? = nil
    ) throws {
        guard FileManager.default.fileExists(atPath: Self.dbPath) else { return }
        let db = try DB(path: Self.dbPath)
        let isCurrent = (try? db.scalar(
            "SELECT is_current FROM providers WHERE id = ? AND app_type = ?",
            [providerID, appType]
        )) == "1"
        let wireApi = "responses"

        let opencodeDict = opencodeModelDict(providerID: providerID, baseURL: p.url, models: models)

        let settingsConfig: String
        if appType == "opencode" {
            settingsConfig = try opencodeSettingsConfig(p, modelDict: opencodeDict)
        } else if appType == "codex" {
            settingsConfig = try codexSettingsConfig(p, models: models, wireApi: wireApi)
        } else {
            settingsConfig = try jsonString(["env": claudeEnv(for: p, models: models)])
        }
        try db.run(
            "UPDATE providers SET settings_config = ? WHERE id = ? AND app_type = ?",
            [settingsConfig, providerID, appType]
        )

        // opencode.json 是共享文件(多 provider 共存),更新非当前 provider 的条目也安全;
        // codex/claude 是单文件单 provider,只有当前激活时才同步,避免覆盖其他 provider 的环境
        if appType == "opencode" {
            try mergeOpencodeProvider(p, providerID: providerID, modelDict: opencodeDict, firstModel: Core.preferredChatModel(models))
            return
        }
        guard isCurrent else { return }
        switch appType {
        case "codex":
            let proxied = (try? String(contentsOfFile: Self.codexConfigPath, encoding: .utf8))
                .flatMap { c -> Bool in
                    let custom = c.components(separatedBy: "[model_providers.custom]").dropFirst().first ?? ""
                    return custom.contains("PROXY_MANAGED") || custom.contains("127.0.0.1:15721")
                } ?? false
            if !proxied {
                try mergeCodexConfig(p, models: models, wireApi: wireApi)
            }
        default:
            // 同 add() 的 live 一致性策略:刷新的是当前激活 provider,live 若仍是旧环境,
            // cc-switch 按 DB is_current 回写时会把刷新结果整块盖回旧 env
            // (2026-09-25 回写污染事故同源)。PROXY_MANAGED(代理接管)不得直写。
            if let claude = readClaudeSettings(),
               ((claude["env"] as? [String: Any])?["ANTHROPIC_AUTH_TOKEN"] as? String) == "PROXY_MANAGED" {
                return
            }
            try mergeEnvIntoClaudeSettings(claudeEnv(for: p, models: models))
        }
    }

    public func providerExists(_ id: String, appType: String) -> Bool {
        providerExists(id: id, appType: appType)
    }

    /// 回写污染签名:baseURL 指向本机回环(CPA 常驻 127.0.0.1:8317 等)。
    /// KeyDrop 托管的直连网关 claude 行/live 不应出现回环端点
    static func isLoopbackURL(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "0.0.0.0"
    }

    /// 对账自愈:cc-switch 按 DB is_current 把 live 回写进当前 provider 行(2026-09-25
    /// sub.tidalrelay 事故)。若 live 在导入后漂移(如用户手动把 Claude 切回 CPA),KeyDrop
    /// 托管的 claude 行会被陈旧 env 整块覆盖。
    /// 检测签名:行内 ANTHROPIC_BASE_URL 指向 loopback 且 ANTHROPIC_AUTH_TOKEN ==
    /// CPA clientKey —— 直连网关的托管行绝不应该是本地代理端点(claude 类型 KeyDrop
    /// 有意不建 CPA 常驻,见 syncCPAResidentEntries)。签名要求两个条件同时命中,
    /// 用户在 cc-switch 手改 key/换网关(非 loopback)一律不碰。
    /// 命中则用条目的 url/key/models 重写该行;该行恰为当前激活且 live 同样是
    /// loopback 陈旧环境时一并修 live,否则用户一切换又把旧 live 写回来。
    /// - Returns: 修复说明;空串 = 未污染/无需修复
    public func repairClobberedClaudeRow(providerID: String, url: String, key: String,
                                         models: [String], cpaClientKey: String) throws -> String {
        guard FileManager.default.fileExists(atPath: Self.dbPath) else { return "" }
        let db = try DB(path: Self.dbPath)
        guard let sc = try db.scalar(
            "SELECT settings_config FROM providers WHERE id = ? AND app_type = 'claude'", [providerID]),
              let data = sc.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = obj["env"] as? [String: Any]
        else { return "" }
        let rowURL = env["ANTHROPIC_BASE_URL"] as? String ?? ""
        let rowKey = env["ANTHROPIC_AUTH_TOKEN"] as? String ?? ""
        // 未污染:行内 key 就是条目 key;非 loopback 的手改(换网关/轮换 key)不碰
        guard rowKey != key, Self.isLoopbackURL(rowURL), rowKey == cpaClientKey else { return "" }
        var p = ParsedKey()
        p.url = url
        p.key = key
        p.model = models.first
        let fixed = try claudeSettingsConfig(p, models: models)
        try db.run(
            "UPDATE providers SET settings_config = ? WHERE id = ? AND app_type = 'claude'",
            [fixed, providerID]
        )
        // 当前行 + live 同污染:连 live 一起修,否则下次回写又盖回来
        if let live = readClaudeSettings(),
           let liveEnv = live["env"] as? [String: Any],
           let liveKey = liveEnv["ANTHROPIC_AUTH_TOKEN"] as? String,
           liveKey != key, liveKey == cpaClientKey,
           Self.isLoopbackURL(liveEnv["ANTHROPIC_BASE_URL"] as? String ?? "") {
            try mergeEnvIntoClaudeSettings(claudeEnv(for: p, models: models))
            return "已修复被回写污染的 provider 行与 live 配置(陈旧 loopback 环境)"
        }
        return "已修复被回写污染的 provider 行(陈旧 loopback 环境)"
    }

    /// 孤儿导入:cc.add 已写入 provider、但 history.append 尚未执行时进程被 kill
    /// (更新重启的毫秒级窗口)→ 产物在、账本无,删除/刷新/对账都不再认领它。
    /// 识别凭据是 cc.add 写入 meta 的 keydrop.origin=import 标记 —— 常驻入口与
    /// 用户手写行没有标记,绝不进入本结果;claimed = 账本全部条目(含已删除)的
    /// ccProviderID,已认领的不算孤儿。url/key 取自行内且都必须存在,缺一跳过。
    public struct CCOrphanImport {
        public let providerID: String
        public let name: String?
        public let appType: String
        public let url: String
        public let key: String
        public let models: [String]
        public let createdAt: TimeInterval?
        public let probeEnabled: Bool
    }

    public func orphanImports(claimed: Set<String>) throws -> [CCOrphanImport] {
        guard FileManager.default.fileExists(atPath: Self.dbPath) else { return [] }
        let db = try DB(path: Self.dbPath)
        let rows = try db.query("""
            SELECT p.id, p.name, p.app_type, p.meta, p.created_at, p.settings_config, e.url
            FROM providers p JOIN provider_endpoints e ON p.id = e.provider_id
            """)
        var out: [CCOrphanImport] = []
        for row in rows {
            guard row.count > 6,
                  let pid = row[0], !claimed.contains(pid),
                  let appType = row[2],
                  let metaStr = row[3],
                  let sc = row[5],
                  let url = row[6], !url.isEmpty
            else { continue }
            guard let metaData = metaStr.data(using: .utf8),
                  let metaObj = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
                  let marker = metaObj["keydrop"] as? [String: Any],
                  (marker["origin"] as? String) == "import"
            else { continue }
            guard let key = Self.providerAPIKey(from: sc, appType: appType), !key.isEmpty else { continue }
            let models = (marker["models"] as? [Any])?.compactMap { $0 as? String } ?? []
            let createdAtMs = row[4].flatMap(Double.init)
            out.append(CCOrphanImport(
                providerID: pid,
                name: row[1],
                appType: appType,
                url: url,
                key: key,
                models: models,
                createdAt: createdAtMs.map { $0 / 1000 },
                probeEnabled: marker["probeEnabled"] as? Bool ?? true
            ))
        }
        return out
    }

    static func ccSwitchStateMayBeStale() -> Bool {
        if let raw = ProcessInfo.processInfo.environment["KEYDROP_FAKE_CC_STATE_CACHED"] {
            return raw == "1"
        }
        return detectedCCSwitchRunning()
    }

    static public func ccSwitchRunning() -> Bool {
        if ProcessInfo.processInfo.environment["KEYDROP_FAKE_CC_RUNNING"] == "1" { return true }
        if ProcessInfo.processInfo.environment["KEYDROP_FAKE_CC_RUNNING"] == "0" { return false }

        return detectedCCSwitchRunning()
    }

    private static func detectedCCSwitchRunning() -> Bool {
        // 官方 macOS bundle id 是 com.ccswitch.desktop。不同安装渠道/旧版本可能只保留
        // 可执行文件名,所以同时按 bundle id、进程名和可执行文件名识别。
        // 这里宁可少写一次 live 配置,也不能在 cc-switch 已运行但未被精确识别时覆盖
        // 它正在管理的 Claude 配置,否则会触发旧 provider 的 settings_config 回写污染。
        if NSWorkspace.shared.runningApplications.contains(where: { app in
            if app.bundleIdentifier == "com.ccswitch.desktop" { return true }
            let names = [app.localizedName, app.executableURL?.lastPathComponent]
                .compactMap { $0?.lowercased() }
            return names.contains { name in
                name == "cc-switch" || name == "cc switch" || name == "ccswitch"
            }
        }) {
            return true
        }

        // CLI/菜单栏进程在部分 macOS 权限场景不会出现在 NSWorkspace 的应用列表中,
        // 但 cc-switch 的真实可执行文件仍可由 libproc 枚举到。不能只依赖
        // NSWorkspace,否则 KeyDrop 会把「运行中」误判成「未运行」并改写 current/live。
        var pids = [pid_t](repeating: 0, count: 1024)
        let pidCount = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        guard pidCount > 0 else { return false }
        for pid in pids.prefix(min(pidCount, pids.count)) where pid > 0 {
            var pathBuffer = [CChar](repeating: 0, count: 4096)
            let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard pathLength > 0 else { continue }
            let executablePath = String(cString: pathBuffer).lowercased()
            if executablePath.contains("/cc switch.app/contents/macos/cc-switch")
                || executablePath.hasSuffix("/cc-switch")
                || executablePath.hasSuffix("/ccswitch") {
                return true
            }
        }
        return false
    }

    private static func ensureDB() throws {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw WriterError.file(
                "cc-switch 数据库不存在: \(dbPath)\n"
                + "提示: 先安装并运行 cc-switch,或设置环境变量 KEYDROP_CC_DB 指向数据库。"
            )
        }
    }

    func defaultName(for url: String) -> String {
        let host = URL(string: url)?.host ?? url
        let df = DateFormatter()
        df.dateFormat = "MMdd-HHmm"
        return "\(host)-\(df.string(from: Date()))"
    }

    public func readSwitchSettings() -> [String: Any]? {
        readJSON(Self.switchSettingsPath)
    }

    public func readClaudeSettings() -> [String: Any]? {
        readJSON(Self.claudeSettingsPath)
    }

    private func updateSwitchSettings(_ id: String?, for appType: String) throws {
        try FileLock.withLock(FileLock.lockPath(for: Self.switchSettingsPath)) {
            var obj = try loadJSONForWrite(Self.switchSettingsPath)
            let key = currentKey(appType)
            if let id { obj[key] = id } else { obj.removeValue(forKey: key) }
            try writeJSON(obj, to: Self.switchSettingsPath)
        }
    }

    private func mergeEnvIntoClaudeSettings(_ env: [String: String]) throws {
        try FileLock.withLock(FileLock.lockPath(for: Self.claudeSettingsPath)) {
            try mergeEnvIntoClaudeSettingsLocked(env)
        }
    }

    private func mergeEnvIntoClaudeSettingsLocked(_ env: [String: String]) throws {
        var obj = try loadJSONForWrite(Self.claudeSettingsPath)
        var existing = (obj["env"] as? [String: Any]) ?? [:]
        let anthropicKeys = env.keys
        // 只清理 KeyDrop 自己写入的键。ALL_PROXY/NO_PROXY 从不出自 claudeEnv,
        // 在清理列表里等于每次导入都删掉用户手写的代理配置
        for k in Array(existing.keys)
        where k.hasPrefix("ANTHROPIC_") || k == "CLAUDE_CODE_SUBAGENT_MODEL"
            || k == "HTTPS_PROXY" || k == "HTTP_PROXY" {
            if !anthropicKeys.contains(k) { existing.removeValue(forKey: k) }
        }
        for (k, v) in env { existing[k] = v }
        obj["env"] = existing
        try writeJSON(obj, to: Self.claudeSettingsPath)
    }

    private func clearOpencodeProvider() throws {
        let path = Self.opencodeConfigPath
        guard FileManager.default.fileExists(atPath: path) else { return }
        var obj = try loadJSONForWrite(path)
        var providers = (obj["provider"] as? [String: Any]) ?? [:]
        providers.removeValue(forKey: "KeyDrop")
        // 兼容旧版单一 KeyDrop key;也清掉以 UUID 命名的孤立项需由 remove 路径处理
        obj["provider"] = providers
        if let model = obj["model"] as? String, model.hasPrefix("KeyDrop/") {
            obj.removeValue(forKey: "model")
        }
        try writeJSON(obj, to: path)
    }

    private func clearOpencodeProvider(id: String) throws {
        let path = Self.opencodeConfigPath
        guard FileManager.default.fileExists(atPath: path) else { return }
        try FileLock.withLock(FileLock.lockPath(for: path)) {
            try clearOpencodeProviderLocked(id: id, path: path)
        }
    }

    private func clearOpencodeProviderLocked(id: String, path: String) throws {
        var obj = try loadJSONForWrite(path)
        var providers = (obj["provider"] as? [String: Any]) ?? [:]
        providers.removeValue(forKey: id)
        providers.removeValue(forKey: "KeyDrop")
        obj["provider"] = providers
        if let model = obj["model"] as? String,
           model.hasPrefix("\(id)/") || model.hasPrefix("KeyDrop/") {
            obj.removeValue(forKey: "model")
        }
        try writeJSON(obj, to: path)
    }

    private func clearLiveEnv() throws {
        // cc-switch 运行时由其独占 live,KeyDrop 不染指(同 add() 的事故修复理由)
        guard !Self.ccSwitchRunning() else { return }
        guard FileManager.default.fileExists(atPath: Self.claudeSettingsPath) else { return }
        try FileLock.withLock(FileLock.lockPath(for: Self.claudeSettingsPath)) {
            try clearLiveEnvLocked()
        }
    }

    private func clearLiveEnvLocked() throws {
        var obj = try loadJSONForWrite(Self.claudeSettingsPath)
        let token = ((obj["env"] as? [String: Any])?["ANTHROPIC_AUTH_TOKEN"] as? String) ?? ""
        guard token != "PROXY_MANAGED" else { return }
        var existing = (obj["env"] as? [String: Any]) ?? [:]
        // 只清 KeyDrop 写过的键(同 mergeEnvIntoClaudeSettingsLocked:ALL_PROXY/NO_PROXY
        // 属用户手写,清掉等于每次删除/还原都顺手清空用户的代理配置)
        for key in Array(existing.keys)
        where key.hasPrefix("ANTHROPIC_") || key == "CLAUDE_CODE_SUBAGENT_MODEL"
            || key == "HTTPS_PROXY" || key == "HTTP_PROXY" {
            existing.removeValue(forKey: key)
        }
        if existing.isEmpty { obj.removeValue(forKey: "env") }
        else { obj["env"] = existing }
        try writeJSON(obj, to: Self.claudeSettingsPath)
    }

    func readJSON(_ path: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func loadJSONForWrite(_ path: String) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            throw WriterError.json("无法读取 \(path)")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WriterError.json("根节点不是对象: \(path)")
        }
        return obj
    }

    private func writeJSON(_ obj: [String: Any], to path: String) throws {
        let data = try JSONSerialization.data(
            withJSONObject: obj,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tmp = url.appendingPathExtension("keydrop-tmp")
        try? FileManager.default.removeItem(at: tmp)
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
        // 凭据文件 0600(与 history/prefs/codex-auth 同级约定):claude settings 写入
        // ANTHROPIC_AUTH_TOKEN,opencode.json 写入上游 API key。replaceItemAt 保留原文件
        // 权限,moveItem 新建按 umask 落 0644,新建路径必须收紧
        if path == Self.claudeSettingsPath || path == Self.opencodeConfigPath {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func jsonString(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

public enum Logger {
    static public func warn(_ s: String) { write(s) }
    static public func info(_ s: String) { write(s) }
    private static func write(_ s: String) {
        let data = (s + "\n").data(using: .utf8) ?? Data()
        FileHandle.standardError.write(data)
    }
}
