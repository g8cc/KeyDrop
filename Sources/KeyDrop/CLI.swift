import Foundation
import KeyDropCore

enum CLI {
    static func run(_ args: [String]) -> Int32 {
        let a = args
        guard !a.isEmpty else {
            print(helpText)
            return 0
        }
        var ccOverride: Bool? = nil
        var grokOverride: Bool? = nil
        var cpaOverride: Bool? = nil
        var dshOverride: Bool? = nil
        var magpieOverride: Bool? = nil
        var modelsOverride: [String] = []
        var editName: String? = nil
        var editKey: String? = nil
        var editNote: String? = nil
        var noVerify = false
        var exportOut: String? = nil
        var importFile: String? = nil
        var importPass: String? = nil
        var noReplay = false
        var davURL: String? = nil
        var davUser: String? = nil
        var davPass: String? = nil
        var davExportPass: String? = nil
        var davSave = false
        var force = false
        var allowProbes = true
        var dshOnly = false
        var appType: String? = nil
        var proxy: String? = nil
        var sizeOverride = ""
        var remaining: [String] = []
        var i = 0
        while i < a.count {
            let t = a[i]
            switch t {
            case "--cc": ccOverride = true
            case "--no-cc": ccOverride = false
            case "--grok": grokOverride = true
            case "--no-grok": grokOverride = false
            case "--cpa": cpaOverride = true
            case "--no-cpa": cpaOverride = false
            case "--dsh": dshOverride = true
            case "--no-dsh": dshOverride = false
            case "--magpie": magpieOverride = true
            case "--no-magpie": magpieOverride = false
            case "--force": force = true
            case "--no-probe": allowProbes = false
            case "--dsh-only": dshOnly = true
            case "--yes", "-y": break
            case "--no-verify": noVerify = true
            case "--out":
                if i + 1 < a.count { exportOut = a[i + 1]; i += 1 }
            case "--file":
                if i + 1 < a.count { importFile = a[i + 1]; i += 1 }
            case "--passphrase":
                if i + 1 < a.count { importPass = a[i + 1]; i += 1 }
            case "--no-replay": noReplay = true
            case "--dav-url":
                if i + 1 < a.count { davURL = a[i + 1]; i += 1 }
            case "--dav-user":
                if i + 1 < a.count { davUser = a[i + 1]; i += 1 }
            case "--dav-pass":
                if i + 1 < a.count { davPass = a[i + 1]; i += 1 }
            case "--export-pass":
                if i + 1 < a.count { davExportPass = a[i + 1]; i += 1 }
            case "--save": davSave = true
            case "--name":
                if i + 1 < a.count {
                    editName = a[i + 1]
                    i += 1
                }
            case "--key":
                if i + 1 < a.count {
                    editKey = a[i + 1]
                    i += 1
                }
            case "--note":
                if i + 1 < a.count {
                    editNote = a[i + 1]
                    i += 1
                }
            case "--app":
                if i + 1 < a.count {
                    appType = a[i + 1].lowercased()
                    i += 1
                }
            case "--model", "--models":
                if i + 1 < a.count {
                    modelsOverride = a[i + 1]
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    i += 1
                }
            case "--cpa-config":
                if i + 1 < a.count {
                    setenv("KEYDROP_CPA_CONFIG", a[i + 1], 1)
                    i += 1
                }
            case "--proxy":
                if i + 1 < a.count {
                    proxy = a[i + 1]
                    i += 1
                }
            case "--size":
                if i + 1 < a.count {
                    sizeOverride = a[i + 1]
                    i += 1
                }
            default: remaining.append(t)
            }
            i += 1
        }
        var cmd = remaining.isEmpty ? "" : remaining.removeFirst()
        if cmd.hasPrefix("--") { cmd = String(cmd.dropFirst(2)) }

        switch cmd {
        case "add":
            let text = inputText(from: remaining)
            guard !text.isEmpty else {
                print("用法: KeyDrop --add <key内容> [--cc|--no-cc] [--magpie|--no-magpie] [--grok|--no-grok] [--cpa|--no-cpa] [--dsh|--no-dsh] [--cpa-config <path>] [--proxy <url>]")
                return 2
            }
            do {
                if dshOnly {
                    let outcome = try Core.shared.addDSHOnly(raw: text, models: modelsOverride.isEmpty ? nil : modelsOverride)
                    print(outcome.lines.joined(separator: "\n"))
                    return outcome.ok ? 0 : 1
                }
                let outcome = try Core.shared.add(
                    raw: text,
                    ccOverride: ccOverride,
                    grokOverride: grokOverride,
                    cpaOverride: cpaOverride,
                    dshOverride: dshOverride,
                    magpieOverride: magpieOverride,
                    models: modelsOverride.isEmpty ? nil : modelsOverride,
                    force: force,
                    appType: appType ?? Core.defaultAppType,
                    appTypeForced: appType != nil,
                    proxy: proxy ?? ProcessInfo.processInfo.environment["KEYDROP_PROXY"],
                    allowProbes: allowProbes
                ) { models in
                    ModelPicker.pick(from: models, title: "测试通过,获取到 \(models.count) 个模型(空格勾选,可多选):") ?? []
                }
                print(outcome.lines.joined(separator: "\n"))
                if outcome.ok { AppLog.info("CLI add ok: \(outcome.lines.joined(separator: "; "))") }
                else { AppLog.error("CLI add failed: \(outcome.lines.joined(separator: "; "))") }
                return outcome.ok ? 0 : 1
            } catch {
                AppLog.error("CLI add error: \(error.localizedDescription)")
                print("失败: \(error.localizedDescription)")
                return 1
            }

        case "picker-test":
            let models = ["kimi-k3", "qwen3.5:397b", "glm-5.2", "minimax-m3", "deepseek-v4-pro"]
            if let picked = ModelPicker.pick(from: models, title: "PICKER TEST:") {
                print("PICKED: \(picked.joined(separator: ", "))")
            } else {
                print("PICKED: nil")
            }
            return 0

        case "parse":
            let text = inputText(from: remaining)
            do {
                let p = try Parser.parseWithFallback(text)
                print("""
                格式: \(p.format)
                名称: \(p.name ?? "-")
                URL:  \(p.url ?? "-")
                模型: \(p.model ?? "-")
                models: \(p.models?.joined(separator: ", ") ?? "-")
                key:  \(p.keyMasked)
                """)
                return 0
            } catch {
                AppLog.error("CLI parse error: \(error.localizedDescription)")
                print("解析失败: \(error.localizedDescription)")
                return 1
            }

        case "list":
            print(Core.shared.list(limit: 50))
            return 0

        case "cpa-sync":
            // 手动触发 CPA 常驻入口同步:不改 CPA 配置,仅把 CPA 固定端点
            // (http://127.0.0.1:8317/v1 + 客户端 key)被动 upsert 进 cc-switch-opencode,
            // claude/codex 反代封杀严不放(并迁移清理历史误建行);
            // 模型来源=config 条目精选列表。用于首次建立或改完配置立刻刷新
            print("同步 CPA 常驻入口到已装工具(opencode/pi/openclaw/hermes/dsh;claude/codex 排除并清理)...")
            let out = Core.shared.syncCPAResidentEntries()
            print(out.isEmpty ? "(已关闭,或无需同步)" : out.joined(separator: "\n"))
            return 0

        case "probe-off", "probe-on":
            guard let id = remaining.first else {
                print("用法: KeyDrop \(cmd) <记录 ID>")
                return 2
            }
            do {
                _ = try Core.shared.setProbeEnabled(entryIDPrefix: id, enabled: cmd == "probe-on")
                print(cmd == "probe-on" ? "已允许此 provider 探测（未立即发起请求）" : "已禁用此 provider 的所有探测")
                return 0
            } catch { print(error.localizedDescription); return 1 }

        case "scan":
            // 全量强制健康探测:staleAfter=0 让所有 active 条目都重测,
            // 结果落盘后 UI 各分区随实际可用性更新
            let before = Core.shared.history.snapshot()
                .filter { $0.status == "active" }
                .reduce(into: [String: String]()) { $0[$1.id] = $1.health ?? "未测" }
            print("全量健康探测中(并发 4,最长约 1 分钟/批)...")
            let sem = DispatchSemaphore(value: 0)
            Core.shared.scanHealth(staleAfter: 0) { _ in sem.signal() }
            sem.wait()
            let active = Core.shared.history.snapshot().filter { $0.status == "active" }
            let entries = active.filter { $0.isProbeEnabled && !$0.isDSHOnly && $0.url != nil && Core.shared.extractKey($0) != nil }
            let skipped = active.count - entries.count
            var dead: [String] = [], quota: [String] = [], err: [String] = [], pending: [String] = []
            var ok = 0, demoted: [String] = []
            for e in entries {
                let prev = before[e.id] ?? "未测"
                let label = "\(e.id.prefix(8)) \(e.name ?? "") \(e.url ?? "")"
                let detail = e.displayHealthDetail.map { String($0.prefix(100)) } ?? ""
                let row = "\(e.availability.label) \(label)\n    原状态:\(prev) | \(detail)"
                switch e.availability {
                case .dead: dead.append(row)
                case .quota: quota.append(row)
                case .error: err.append(row)
                case .available, .proxyAvailable:
                    if e.availability == .proxyAvailable || (prev != "ok" && prev != "proxy-ok") {
                        demoted.append("\(e.availability.label) \(label)")
                    }
                    ok += 1
                default: pending.append(row)
                }
            }
            var out: [String] = []
            out.append("═══ 探测结果(\(entries.count) 条符合探测条件，\(skipped) 条跳过)═══")
            for (title, rows) in [("认证失败", dead), ("额度耗尽", quota), ("探测失败", err), ("需关注或待验证", pending), ("状态变化", demoted)] where !rows.isEmpty {
                out.append("── \(title) \(rows.count) 条 ──")
                out.append(rows.joined(separator: "\n"))
            }
            out.append("═══ 统计:已验证可用 \(ok) / 额度耗尽 \(quota.count) / 需关注或待验证 \(pending.count) / 失败 \(err.count + dead.count) ═══")
            print(out.joined(separator: "\n"))
            return 0

        case "delete", "rm":
            guard let target = remaining.first else {
                print("用法: KeyDrop --delete <历史ID前缀或内容片段>")
                return 2
            }
            do {
                print(try Core.shared.delete(entryIDPrefix: target))
                return 0
            } catch {
                AppLog.error("CLI delete error: \(error.localizedDescription)")
                print("删除失败: \(error.localizedDescription)")
                return 1
            }

        case "refresh":
            guard let target = remaining.first else {
                print("用法: KeyDrop --refresh <历史ID前缀>")
                return 2
            }
            do {
                let msg = try Core.shared.refreshModels(entryIDPrefix: target, proxy: proxy) { models in
                    ModelPicker.pick(from: models, title: "共 \(models.count) 个模型(空格勾选):") ?? []
                }
                print(msg)
                return 0
            } catch {
                AppLog.error("CLI refresh error: \(error.localizedDescription)")
                print("刷新失败: \(error.localizedDescription)")
                return 1
            }

        case "reimport":
            guard let target = remaining.first else {
                print("用法: KeyDrop --reimport <历史ID前缀>")
                return 2
            }
            do {
                print(try Core.shared.reimportToCC(entryIDPrefix: target))
                return 0
            } catch {
                AppLog.error("CLI reimport error: \(error.localizedDescription)")
                print("重新导入失败: \(error.localizedDescription)")
                return 1
            }

        case "edit":
            guard let target = remaining.first else {
                print("用法: KeyDrop --edit <历史ID前缀> [--model <模型1,模型2>] [--name <名称>] [--key <新key>] [--note <备注>] [--no-verify]")
                return 2
            }
            do {
                let msg = try Core.shared.editEntry(
                    entryIDPrefix: target,
                    models: modelsOverride.isEmpty ? nil : modelsOverride,
                    name: editName,
                    key: editKey,
                    note: editNote,
                    verify: !noVerify
                )
                print(msg)
                return 0
            } catch {
                AppLog.error("CLI edit error: \(error.localizedDescription)")
                print("编辑失败: \(error.localizedDescription)")
                return 1
            }

        case "self-heal":
            let msgs = Core.shared.selfHeal()
            if msgs.isEmpty { print("无需修复") } else { print(msgs.joined(separator: "\n")) }
            return 0

        case "dsh-reconcile":
            let lines = Core.shared.reconcileDSH()
            if lines.isEmpty {
                print("DSH 对账: 无差异,settings.yaml 与账本一致")
            } else {
                print(lines.joined(separator: "\n"))
            }
            return 0

        case "dsh-repair-profiles":
            do {
                let count = try DSHWriter.repairCordisProfiles()
                print("已修复 \(count) 个 Cordis profile")
                return 0
            } catch {
                print("DSH profile 修复失败: \(error.localizedDescription)")
                return 1
            }

        case "dsh-converge":
            do {
                let removed = try Core.shared.dshConverge(keepLatest: 1)
                if removed.isEmpty {
                    print("无需收敛:所有认领路由都在 settings.yaml 里(或仅保留最近 1 个)")
                } else {
                    print("已摘除 \(removed.count) 个积压条目的 dsh 标(保留最近 1 个):")
                    for r in removed { print("  \(r)") }
                }
                return 0
            } catch {
                print("DSH 收敛失败: \(error.localizedDescription)")
                return 1
            }

        case "status":
            print("cc-switch DB:  \(CCSwitchWriter.dbPath)")
            print("switch 设置:   \(CCSwitchWriter.switchSettingsPath)")
            print("claude 设置:   \(CCSwitchWriter.claudeSettingsPath)")
            print("cc-switch 运行中: \(CCSwitchWriter.ccSwitchRunning())")
            print("CPA 配置:      \(Core.shared.prefs.resolvedCPAConfig() ?? "未找到")")
            print(LLMParser.configSummary())
            let cc = CCSwitchWriter()
            let switchSettings = cc.readSwitchSettings() ?? [:]
            if let db = try? DB(path: CCSwitchWriter.dbPath) {
                for appType in ["claude", "codex", "opencode"] {
                    let key = "currentProvider" + appType.prefix(1).uppercased() + appType.dropFirst()
                    let fileID = switchSettings[key] as? String
                    print("当前 provider (settings \(appType)): \(fileID ?? "未设置")")
                    if let row = try? db.query(
                        "SELECT id, name FROM providers WHERE app_type=? AND is_current=1 LIMIT 1",
                        [appType]
                    ).first, let id = row[0] {
                        print("当前 provider (DB \(appType)):       \(id) \(row[1] ?? "")")
                    } else {
                        print("当前 provider (DB \(appType)):       未设置")
                    }
                }
            }
            if let claude = cc.readClaudeSettings(),
               let env = claude["env"] as? [String: Any] {
                let token = (env["ANTHROPIC_AUTH_TOKEN"] as? String) ?? ""
                // 无论长度一律不打完整 token:status 输出常被重定向/粘贴分享
                let masked = token.isEmpty ? "-" : (token.count > 10 ? String(token.prefix(6)) + "…" : String(repeating: "*", count: max(token.count, 6)))
                print("claude settings: \(env["ANTHROPIC_BASE_URL"] ?? "-") token=\(masked)")
            }
            return 0

        case "image-add":
            return cmdImageAdd(remaining, models: modelsOverride, proxy: proxy, cpaOverride: cpaOverride)

        case "image":
            return cmdImageGenerate(remaining, models: modelsOverride, size: sizeOverride, proxy: proxy)

        case "mcp-image":
            return MCPImageServer.run()

        case "proxy-pool":
            return runProxyPool(remaining)

        case "verify":
            guard let target = remaining.first else {
                print("用法: KeyDrop verify <历史ID前缀>  # 能力阶梯真伪鉴定(约 6 次请求)")
                return 2
            }
            do {
                let msg = try Core.shared.verifyModelAuthenticity(entryIDPrefix: target)
                print(msg)
                return 0
            } catch {
                print("鉴定失败: \(error.localizedDescription)")
                return 1
            }

        case "webdav-push", "webdav-pull":
            let isPush = cmd == "webdav-push"
            if let u = davURL { Prefs.shared.webdavURL = u }
            if let u = davUser { Prefs.shared.webdavUser = u }
            if let p = davPass { Prefs.shared.webdavPass = p }
            if let p = davExportPass { Prefs.shared.webdavExportPass = p }
            if davSave { try? Prefs.shared.save() }
            do {
                let msg = isPush ? try Core.shared.webdavPush() : try Core.shared.webdavPull(replay: !noReplay)
                print(msg)
                return 0
            } catch {
                print("WebDAV \(isPush ? "推送" : "拉取")失败: \(error.localizedDescription)")
                print("配置: KeyDrop webdav-push --dav-url <目录> --dav-user <账号> --dav-pass <密码> --export-pass <账本口令> [--save]")
                return 1
            }

        case "export":
            guard let out = exportOut, let pass = importPass, pass.count >= 8 else {
                print("用法: KeyDrop export --out <文件> --passphrase <口令(至少 8 位)>")
                return 2
            }
            do {
                let data = try Core.shared.exportLedger(passphrase: pass)
                try data.write(to: URL(fileURLWithPath: out), options: .atomic)
                print("已导出: \(out)(\(data.count) 字节,端到端加密;导入: KeyDrop import --file <文件> --passphrase <口令>)")
                return 0
            } catch {
                print("导出失败: \(error.localizedDescription)")
                return 1
            }

        case "import":
            guard let file = importFile, let pass = importPass else {
                print("用法: KeyDrop import --file <导出文件> --passphrase <口令> [--no-replay]")
                return 2
            }
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: file))
                print(try Core.shared.importLedger(data, passphrase: pass))
                if !noReplay {
                    for line in Core.shared.replayArtifacts() { print(line) }
                } else {
                    print("产物重放已跳过(--no-replay);需要时执行 KeyDrop self-heal 或逐条重新导入")
                }
                return 0
            } catch {
                print("导入失败: \(error.localizedDescription)")
                return 1
            }

        case "help", "h":
            print(helpText)
            return 0

        default:
            print("未知命令: \(cmd)\n")
            print(helpText)
            return 2
        }
    }

    /// CPA OAuth 账号 × 代理池自动绑定(CLI 入口)。
    /// 流程:读代理列表 → 并发测连通 → 粘性计划 → 写回 auth 文件(CPA 热重载生效)。
    private static func runProxyPool(_ args: [String]) -> Int32 {
        var file: String?
        var authDir: String?
        var types: Set<String>?
        var target = "https://grok.com"
        var timeout = 8.0
        var concurrency = 64
        var dryRun = false
        var noCheck = false
        var jsonOut = false
        var strict = false
        var i = 0
        while i < args.count {
            let t = args[i]
            switch t {
            case "--file":
                guard i + 1 < args.count else { print("--file 需要参数"); return 2 }
                file = args[i + 1]; i += 1
            case "--auth-dir":
                guard i + 1 < args.count else { print("--auth-dir 需要参数"); return 2 }
                authDir = args[i + 1]; i += 1
            case "--type":
                guard i + 1 < args.count else { print("--type 需要参数"); return 2 }
                types = Set(args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }); i += 1
            case "--target":
                guard i + 1 < args.count else { print("--target 需要参数"); return 2 }
                target = args[i + 1]; i += 1
            case "--timeout":
                guard i + 1 < args.count, let v = Double(args[i + 1]), v > 0 else { print("--timeout 需要正数"); return 2 }
                timeout = v; i += 1
            case "--concurrency":
                guard i + 1 < args.count, let v = Int(args[i + 1]), v > 0 else { print("--concurrency 需要正整数"); return 2 }
                concurrency = v; i += 1
            case "--dry-run": dryRun = true
            case "--no-check": noCheck = true
            case "--json": jsonOut = true
            case "--strict": strict = true
            default:
                print("未知参数: \(t)\n")
                print("用法: KeyDrop proxy-pool --file <代理列表> [--auth-dir <路径>] [--type xai] [--target <URL>] [--timeout 8] [--concurrency 64] [--dry-run] [--no-check] [--strict] [--json]")
                return 2
            }
            i += 1
        }

        // 省略 --file 时默认读 ~/.keydrop/proxy-pool.txt(不进 git 的付费凭据,放仓库目录会泄漏)
        let defaultPoolFile = NSHomeDirectory() + "/.keydrop/proxy-pool.txt"
        guard let proxyFile = file ?? (FileManager.default.fileExists(atPath: defaultPoolFile) ? defaultPoolFile : nil) else {
            print("用法: KeyDrop proxy-pool --file <代理列表> [--dry-run] ...\n代理列表: 每行一条,格式 http://host:port 或 socks5://user:pass@host:port,裸 host:port 默认补 http://,# 为注释\n省略 --file 时默认读取 \(defaultPoolFile)")
            return 2
        }
        // API 模式下凭据经管理 API 读写,auth-dir 路径无意义(defaultAuthDir 会 stat
        // Documents 下的路径,是 TCC「文稿」弹窗来源);文件模式仍需本地目录
        let dir = authDir ?? (CPAAPI.apiMode ? nil : ProxyPool.defaultAuthDir())
        if !CPAAPI.apiMode {
            guard let dir, FileManager.default.fileExists(atPath: dir) else {
                print("未找到 CPA auth-dir(--auth-dir 指定,或 CPA config 同级 auth-dir 目录;或在 KeyDrop 里配置 CPA 管理 API 密钥走 API 模式)")
                return 1
            }
        }
        guard let text = try? String(contentsOfFile: proxyFile, encoding: .utf8) else {
            print("无法读取代理列表: \(proxyFile)")
            return 1
        }
        let urls = ProxyPool.loadProxyList(text)
        guard !urls.isEmpty else {
            print("代理列表为空: \(proxyFile)")
            return 1
        }
        let allAccounts = ProxyPool.scanAccounts(authDir: dir ?? "", types: types)
        guard !allAccounts.isEmpty else {
            print("无匹配账号: \(CPAAPI.apiMode ? "CPA 管理 API" : "auth-dir \(dir ?? "")")")
            return 1
        }
        // 禁用账号不参与分配也不动其文件(用户手动停的,不替他做主)
        let accounts = allAccounts.filter { !$0.disabled }

        var proxies: [ProxyPool.PoolProxy]
        if noCheck {
            // 盲绑:信任列表顺序,全部视为存活;既有池外绑定按存活保留
            proxies = urls.map { ProxyPool.PoolProxy(url: $0, status: .alive, latencyMs: 0) }
        } else {
            print("检查代理池: \(urls.count) 条 → 目标 \(target) · 并发 \(concurrency) · 超时 \(Int(timeout))s")
            var done = 0
            let lock = NSLock()
            let started = Date()
            proxies = ProxyPool.checkProxies(urls, target: target, timeout: timeout, concurrency: concurrency) { _ in
                lock.lock()
                done += 1
                let n = done
                lock.unlock()
                if n % 200 == 0 || n == urls.count {
                    print("  进度 \(n)/\(urls.count)")
                }
            }
            let alive = proxies.filter { $0.status == .alive }.count
            let elapsed = Int(Date().timeIntervalSince(started))
            print("检查完成: 存活 \(alive) / 失效 \(urls.count - alive) · 用时 \(elapsed)s")
            if alive == 0 {
                print("池内无存活代理,终止(不改动任何账号)")
                return 1
            }
        }

        // docker 判定需要 config 正文;API 模式必须走管理 API 取文本 ——
        // locateConfig() 会 stat KEYDROP_CPA_CONFIG/prefs/默认候选路径,
        // 路径在 ~/Documents 下时这一步就是一次 TCC「文稿」弹窗
        let configContent: String
        if CPAAPI.apiMode {
            configContent = (try? CPAAPI.readConfigText(path: "")) ?? ""
        } else {
            let cfg = CPAWriter.locateConfig()
            configContent = cfg.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        }
        let plan = ProxyPool.planBinding(accounts: accounts, proxies: proxies, strictPoolOnly: strict)
        let counts = Dictionary(grouping: plan.bindings, by: \.action).mapValues(\.count)

        if jsonOut {
            let payload: [String: Any] = [
                "authDir": dir ?? NSNull(),
                "accounts": accounts.count,
                "proxiesTotal": urls.count,
                "proxiesAlive": proxies.filter { $0.status == .alive }.count,
                "spares": plan.spares,
                "bindings": plan.bindings.map { ["account": $0.accountID, "file": $0.fileName, "action": $0.action.rawValue, "old": $0.oldProxy ?? "", "new": $0.newProxy ?? "", "note": $0.note] }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
               let s = String(data: data, encoding: .utf8) {
                print(s)
            }
            return 0
        }

        let typeDesc = types.map { Array($0).sorted().joined(separator: "/") } ?? "全部"
        print("账号: \(accounts.count) 个(\(typeDesc)),禁用 \(allAccounts.count - accounts.count) 个不参与分配")
        print("计划: 保留 \(counts[.kept] ?? 0) · 新绑定 \(counts[.assigned] ?? 0) · 替换 \(counts[.replaced] ?? 0) · 清除 \(counts[.cleared] ?? 0) · 不动 \(counts[.untouched] ?? 0) · 备用余 \(plan.spares.count)")

        let changed = plan.bindings.filter { $0.action == .assigned || $0.action == .replaced || $0.action == .cleared }
        for b in changed.prefix(30) {
            let from = b.oldProxy ?? "(无)"
            let to = b.newProxy ?? "(清除→全局代理)"
            print("  [\(b.action.rawValue)] \(b.accountID): \(from) → \(to)")
        }
        if changed.count > 30 { print("  … 其余 \(changed.count - 30) 条略(--json 可看全量)") }

        if dryRun {
            print("dry-run:未写入任何文件")
            return 0
        }
        do {
            let written = try ProxyPool.apply(bindings: plan.bindings, accounts: accounts, configContent: configContent)
            let isDocker = configContent.contains("host.docker.internal")
            print("已写入 \(written) 个 auth 文件\(isDocker ? "(docker 部署:loopback 代理已改写为 host.docker.internal)" : "")")
            print("完成。CPA 会热重载 auth 目录,无需重启容器。")
            return 0
        } catch {
            print("写入失败: \(error.localizedDescription)")
            return 1
        }
    }

    private static func inputText(from args: [String]) -> String {
        guard !args.isEmpty else { return "" }
        if args.count == 1 {
            let value = args[0]
            if value == "-" {
                return String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            }
            let expanded = NSString(string: value).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                // 先看大小再读:参数可能指向 GB 级文件,无条件读会 OOM。
                // 正常输入是 key 文本/配置/zip 路径,8MB 已远超实际需要。
                // 超限时原样返回路径,由 Parser.parseFile 给出统一的「文件过大」报错
                let maxBytes = 8_000_000
                let size = (try? FileManager.default.attributesOfItem(atPath: expanded))?[.size] as? Int
                // size 取不到(stat 失败)时也读,但用 count 兜住上限
                if size.map({ $0 <= maxBytes }) ?? true,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: expanded)),
                   data.count <= maxBytes,
                   let s = String(data: data, encoding: .utf8) {
                    return s
                }
            }
            return value
        }
        return args.joined(separator: " ")
    }

    private static func cmdImageAdd(_ args: [String], models: [String], proxy: String?, cpaOverride: Bool? = nil) -> Int32 {
        guard args.count >= 2 else {
            print("用法: keydrop image-add <key> <url> [--model 名称] [--no-cpa 强制直连]")
            return 2
        }
        let key = args[0].trimmingCharacters(in: .whitespaces)
        let url = args[1].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !url.isEmpty else {
            print("用法: keydrop image-add <key> <url>")
            return 2
        }
        print("探测 \(url) 生图能力…")
        let probe = ImageAPI.probe(baseURL: url, key: key, proxy: proxy)
        guard probe.supported else {
            print("✗ 该渠道不支持生图: \(probe.detail)")
            return 1
        }
        // 默认取探测列表里的生图模型(网关 /models 全量列表常混着上百文本模型,
        // 直接取 first 会把文本模型当选定生图模型);无标识时退回旧行为
        let imageModels = probe.models.filter { Core.isNonChatModel($0) && $0.contains("image") }
        let picked = models.isEmpty ? (imageModels.first ?? probe.models.first ?? "gpt-image-1") : models.first!
        var via = "direct"
        var epNote = ""
        // CPA 在跑(能找到 config)且未被 --no-cpa 强制关闭:把 key+模型写进 CPA
        // 独立生图条目(name=<host>-image, image: true),本地渠道改指向 CPA 常驻
        // 端点 —— 多 key 轮询/失效剔除/热重载全部由 CPA 接管,后续再 image-add
        // 另一家,所有工具无需重配,agent 传 model 参数即自动路由
        if cpaOverride != false, let cfg = Prefs.shared.resolvedCPAConfig() {
            let writer = CPAWriter(configPath: cfg)
            do {
                let msg = try writer.addImageChannel(baseURL: url, key: key,
                                                     models: [picked], proxy: proxy)
                print("✓ \(msg)")
                if let ep = CPAWriter.endpointInfo() {
                    via = "cpa"
                    epNote = ep.baseURL
                }
            } catch {
                print("⚠ 写入 CPA 失败(\(error.localizedDescription)),回退直连渠道")
            }
        }
        let channel = ImageChannel(url: via == "cpa" ? epNote + "/v1" : url,
                                   key: via == "cpa" ? (CPAWriter.endpointInfo()?.clientKey ?? "") : key,
                                   model: picked, via: via)
        do {
            try ImageChannelStore.save(channel)
        } catch {
            print("✗ 保存渠道失败: \(error.localizedDescription)")
            return 1
        }
        var existed: [String: Bool] = [:]
        do {
            existed = try ImageMCPWriter.writeAll()
        } catch {
            print("⚠ MCP 配置写入失败: \(error.localizedDescription)")
        }
        print("✓ 生图渠道已保存(\(via == "cpa" ? "经 CPA 聚合端点" : "直连"))")
        print("  接口: \(channel.url)/images/generations")
        print("  key:  \(channel.keyMasked)")
        print("  模型: \(picked)")
        if via == "cpa" {
            print("  上游: \(url)(key 已存 CPA config;换渠道/加 key 直接再跑 image-add)")
        } else {
            let shown = imageModels.isEmpty ? probe.models : imageModels
            if !shown.isEmpty {
                print("  可用模型: \(shown.joined(separator: ", "))")
            }
        }
        if !existed.isEmpty {
            let parts = existed.map { k, v in "\(k)=\(v ? "已存在" : "已写入")" }
            print("  MCP 注册: \(parts.joined(separator: " "))")
        }
        print("对话中直接说「画一张…」,agent 会调用 generate_image 工具")
        print("命令行直出: keydrop image \"一只猫\" --model \(picked)")
        return 0
    }

    private static func cmdImageGenerate(_ args: [String], models: [String], size: String, proxy: String?) -> Int32 {
        guard !args.isEmpty else {
            print("用法: keydrop image \"图片描述\" [--model 名称] [--size 1024x1024]")
            return 2
        }
        guard let channel = ImageChannelStore.load() else {
            print("✗ 未配置生图渠道,先运行: keydrop image-add <key> <url>")
            return 1
        }
        let prompt = args.joined(separator: " ")
        let model = models.first ?? channel.model
        let sz = size.isEmpty ? "1024x1024" : size
        print("生成中… model=\(model) size=\(sz)")
        do {
            let path = try ImageAPI.generate(
                baseURL: channel.url, key: channel.key,
                prompt: prompt, model: model, size: sz, proxy: proxy
            )
            print("✓ 图片已保存: \(path)")
            return 0
        } catch {
            print("✗ 生成失败: \(error.localizedDescription)")
            return 1
        }
    }

    static let helpText = """
    KeyDrop — 贴 key 即用
    用法:
      KeyDrop                        启动菜单栏小窗
      KeyDrop --add "<内容>"         解析→测试→选模型→添加(明文/base64/JSON/zip路径/文件路径/curl命令)
                                      [--cc|--no-cc] [--grok|--no-grok] [--cpa|--no-cpa] [--cpa-config <path>]
                                       [--dsh|--no-dsh] [--magpie|--no-magpie] (Magpie 默认自动识别本机安装)
                                       [--app claude|opencode|codex|grok] [--model 名称1,名称2] [--force 跳过本次测试] [--no-probe 禁用此 provider 探测]
                                       [--proxy http://127.0.0.1:7890] (或环境变量 KEYDROP_PROXY)
      KeyDrop --parse "<内容>"       只看解析结果,不写入
      KeyDrop --list                 历史记录
      KeyDrop scan                   探测允许探测的 provider，刷新各可用性分区
      KeyDrop probe-off <ID>          禁用此 provider 的全部探测
      KeyDrop probe-on <ID>           重新允许探测（不会立即发起请求）
      KeyDrop proxy-pool             CPA OAuth 账号 × 代理池粘性自动绑定(--file 必填)
                                     [--file <代理列表>] [--auth-dir <路径>] [--type xai]
                                     [--target <检查URL>] [--timeout 8] [--concurrency 64]
                                     [--dry-run] [--no-check 盲绑] [--strict 接管池外绑定] [--json]
      KeyDrop --delete <ID前缀|片段> 删除该条(自动还原/回退)
      KeyDrop --refresh <ID前缀>     重新测试并更新模型列表
      KeyDrop --status               查看当前状态
      KeyDrop --self-heal            检查并重建丢失的 cc-switch provider
      KeyDrop dsh-reconcile          DSH 全量对账:清孤儿路由/修漂移/自愈凭据/检测补丁层残留
      KeyDrop --add <内容> --dsh-only   仅导入 DSH，请在 DSH 内验证
      KeyDrop dsh-repair-profiles     修复 Cordis 中遗留的 KeyDrop provider 重复项
      KeyDrop dsh-converge           立即摘除积压的 dsh 标(保留最近 1 个)
      KeyDrop --image-add <key> <url> 导入生图渠道(探测 /v1/images/generations)
                                       [--model 名称] [--no-cpa 强制直连] → 自动注册 claude/codex/opencode MCP
                                       检测到 CPA 配置时:key+模型写入 CPA 独立生图条目
                                       (image: true),渠道指向 CPA 端点,多 key/多渠道 CPA 聚合路由
      KeyDrop --image "描述"          用已存渠道直接生图 [--model] [--size]
      KeyDrop --mcp-image             MCP stdio server(供 claude/codex agent 调用)
    """
}
