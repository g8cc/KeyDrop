import Foundation
import KeyDropCore

enum HistoryTests {
    static func entry(_ id: String, ts: TimeInterval) -> HistoryEntry {
        HistoryEntry(
            id: id, ts: ts, raw: "sk-\(id)", format: "test", name: "p-\(id)",
            url: "https://x.com/v1", model: nil, models: nil, key: "sk-\(id)",
            keyMasked: "sk-…\(id)", targets: ["ccswitch-opencode"], ccProviderID: nil,
            ccRenamedFrom: nil, ccRenamedTo: nil, cpaConfigPath: nil,
            status: "active", note: nil, health: "ok", healthDetail: nil, healthAt: nil
        )
    }

    static func run(_ h: Harness) {
        h.runSuite("History.专用模态旧文本采样不代表模型失败或通过") { t in
            var record = entry("modality-evidence", ts: 1)
            record.models = ["xing4.1-preview", "Xing-Video2.1", "xing-audio3.0"]
            record.healthAt = 20
            record.modelProbeLog = record.scopedProbePoints([
                "xing4.1-preview": ProbePoint(t: 20, ms: 10, ok: true),
                "Xing-Video2.1": ProbePoint(t: 20, ms: 10, ok: false),
                "xing-audio3.0": ProbePoint(t: 20, ms: 10, ok: true)
            ]).mapValues { [$0] }
            t.equal(record.upstreamModelStatus.passed, 1, "专用模型的旧 chat 成功不能冒充模态验证")
            t.equal(record.upstreamModelStatus.failed, 0, "专用模型的旧 chat 失败不判定模态失败")
            t.equal(record.upstreamModelStatus.untested, 2, "保留明确的未验证状态")
            t.equal(Set(record.modelUptimes.keys), Set(["xing4.1-preview"]), "专用模型旧文本样本不生成模态通过率")
            t.contains(record.upstreamModelStatusLabel, "需对应接口验证", "状态说明专用模型的验证限制")
            t.expect(record.modelProbeLog?["Xing-Video2.1"]?.isEmpty == false, "原采样保留以供追溯")
        }
        h.runSuite("History.CPA stale badge cannot contradict current upstream evidence") { t in
            var e = entry("crouter-stale-cpa", ts: 1)
            e.targets = ["cpa"]
            e.model = "fixture-chat"
            e.health = "proxy-ok"
            e.healthAt = 20
            e.viaCPAOk = false
            e.viaCPAAt = 10
            e.modelProbeLog = e.scopedProbePoints(["fixture-chat": ProbePoint(t: 20, ms: 2, ok: true)]).mapValues { [$0] }
            t.equal(e.availability, .chainUnverified, "旧 CPA 失败不能冒充本轮失败")
            e.viaCPAOk = true
            t.equal(e.availability, .chainUnverified, "旧 CPA 成功也不能冒充本轮通过")
            t.contains(e.richTooltip, "上游模型：1/1 通过", "上游实测成功不能显示为模型未验证")
            t.contains(e.richTooltip, "CPA：0/1 通过 · 1 未验证", "单独说明仍缺少的链路证据")
            t.expect(!e.richTooltip.contains("CPA 链路: ✓ 正常"), "历史成功不能显示为当前 CPA 正常")
        }
        h.runSuite("History.CPA presentation separates selected model evidence") { t in
            var e = entry("cpa-evidence", ts: 1)
            e.healthAt = 20
            e.targets = ["cpa"]
            e.models = ["chat-a", "chat-b", "gpt-image-2"]
            func setPoints(_ points: [String: ProbePoint]) {
                e.modelProbeLog = e.scopedProbePoints(points).mapValues { [$0] }
            }
            setPoints(["chat-a": ProbePoint(t: 20, ms: 1, ok: true, cpa: true),
                       "chat-b": ProbePoint(t: 20, ms: 1, ok: true),
                       "gpt-image-2": ProbePoint(t: 20, ms: 1, ok: true)])
            t.equal(e.upstreamModelStatus.passed, 2, "仅对话模型已通过，生图模型需对应接口验证")
            t.equal(e.cpaModelStatus.total, 2, "生图模型不参与 CPA chat 统计")
            t.equal(e.cpaModelStatus.passed, 1, "只计算真正通过的 CPA 模型")
            t.expect(e.currentCPAResult == nil && !e.healthColor.ok, "部分链路没测不能整行标绿")
            setPoints(["chat-a": ProbePoint(t: 20, ms: 1, ok: true, cpa: true),
                       "chat-b": ProbePoint(t: 20, ms: 1, ok: true, cpa: false),
                       "gpt-image-2": ProbePoint(t: 20, ms: 1, ok: true)])
            e.viaCPAOk = true
            t.equal(e.currentCPAResult, false, "逐模型失败优先于旧条目级成功")
            t.equal(e.availability, .chainError, "已知链路失败明确归需关注")
            t.equal(e.upstreamModelStatus.failed, 0, "链路失败不冒充上游模型失败")
            e.models = ["chat-a", "gpt-image-2"]
            t.equal(e.currentCPAResult, true, "取消失败模型后按当前选择判断")
            t.equal(e.availability, .partial, "对话链路已通过，专用模型仍未验证")
            e.key = "sk-replaced-fixture"
            t.expect(e.currentCPAResult == nil, "旧 key 的链路成功不证明新 key")
            t.equal(e.upstreamModelStatus.untested, 2, "换 key 后旧上游采样也不再有效")
            e.targets = []
            t.expect(e.cpaStatusLabel == nil && e.currentCPAResult == nil, "移除 CPA 目标后不展示旧徽章")
            e.targets = ["cpa"]
            e.models = ["gpt-image-2"]
            t.expect(e.cpaStatusLabel == nil, "纯非 chat 条目不要求 CPA chat 采样")
        }
        h.runSuite("History.CPA untested routes are not fully available") { t in
            var e = entry("untested-cpa", ts: 1)
            e.healthAt = 10
            e.targets = ["cpa"]
            e.models = ["model-a", "model-b"]
            e.modelProbeLog = ["model-a": [ProbePoint(t: 10, ms: 1, ok: true, cpa: true)],
                               "model-b": [ProbePoint(t: 10, ms: 1, ok: true)]]
            e.viaCPAOk = true
            e.viaCPAAt = 10
            t.expect(HistorySections([e]).available.isEmpty, "有模型未测 CPA 不得整行全部通过")
            t.equal(e.modelStatus.untested, 1, "上游通过但 CPA 未测应显示待验证")
            e.viaCPAOk = nil
            e.modelProbeLog = nil
            t.expect(!HistorySections([e]).unverified.isEmpty, "无 CPA 实测归待验证")
        }
        h.runSuite("History.monitoring section regression") { t in
            var e = entry("section-evidence", ts: 1)
            e.healthAt = 10
            e.targets = ["cpa"]
            e.viaCPAOk = false
            e.viaCPAAt = 10
            t.expect(HistorySections([e]).available.isEmpty, "CPA 失败不能留在可用列表")
            e.viaCPAOk = nil
            e.failStreak = 1
            t.expect(HistorySections([e]).available.isEmpty, "待复测不能留在可用列表")
            e.failStreak = nil
            e.health = "reachable"
            t.expect(HistorySections([e]).available.isEmpty, "仅目录可达不能留在可用列表")
            e.health = nil
            t.expect(HistorySections([e]).available.isEmpty, "未验证不能留在可用列表")
            e.health = "ok"
            e.models = ["works", "fails"]
            e.modelProbeLog = ["works": [ProbePoint(t: 10, ms: 1, ok: true)],
                               "fails": [ProbePoint(t: 10, ms: nil, ok: false)]]
            t.expect(!e.healthColor.ok, "部分模型失败需要独立状态，不能整行显示全绿")
            t.expect(HistorySections([e]).available.isEmpty, "部分模型失败归需关注列表")
            e.models = ["fails"]
            t.expect(e.availability != .quota, "普通模型失败不应被误称为额度耗尽")
            e.models = []
            e.model = "fails"
            t.expect(!e.healthColor.ok, "空 models 不能忽略实际默认模型的失败")
        }
        h.runSuite("History.monitoring stale CPA sample regression") { t in
            let env = try TestEnv("hist-stale-cpa-sample")
            defer { env.cleanup() }
            let store = HistoryStore()
            var e = entry("stale-cpa", ts: 1)
            e.healthAt = 10
            e.targets = ["cpa"]
            e.viaCPAOk = false
            e.viaCPAAt = 10
            try store.append(e)
            e.health = "proxy-ok"
            try store.mergeHealth([e], at: 20)
            let saved = store.find(idPrefix: e.id)!
            t.equal(saved.viaCPAAt, 10, "保留上次 CPA 测试的真实时间")
            t.expect(saved.probeLog?.last?.cpa == nil, "本轮没测 CPA，不能复制旧失败制造新的红点")
        }
        h.runSuite("History.monitoring sections cover every current state") { t in
            var good = entry("good", ts: 1)
            good.healthAt = 10
            good.models = ["a", "b"]
            good.modelProbeLog = ["a": [ProbePoint(t: 1, ms: nil, ok: false), ProbePoint(t: 10, ms: 1, ok: true)],
                                  "b": [ProbePoint(t: 10, ms: 1, ok: true)]]
            t.equal(good.availability, .available, "历史红点不阻止最新全部恢复的记录可用")
            var partial = good
            partial.id = "partial"
            partial.modelProbeLog?["b"] = [ProbePoint(t: 10, ms: nil, ok: false)]
            t.equal(partial.availability, .partial, "明确区分部分成功")
            t.equal(partial.modelStatus.passed, 1, "按当前选中模型计数")
            t.equal(partial.modelStatus.failed, 1, "失败数与颜色口径一致")
            var pending = good
            pending.id = "pending"
            pending.modelProbeLog = nil
            t.equal(pending.availability, .unverified, "配置模型无样本不能借用 key 的成功")
            var quota = good
            quota.id = "quota"; quota.health = "quota"
            var dead = good
            dead.id = "dead"; dead.health = "dead"
            let sections = HistorySections([good, partial, pending, quota, dead])
            t.equal(sections.available.map(\.id), [good.id], "全部验证通过才进入可用区")
            t.equal(sections.attention.map(\.id), [partial.id], "部分成功单列需关注")
            t.equal(sections.unverified.map(\.id), [pending.id], "未采样单列待验证")
            t.equal(sections.quota.map(\.id), [quota.id], "只有明确额度原因归额度区")
            t.equal(sections.dead.map(\.id), [dead.id], "认证失败归失败区")
            t.equal(sections.okCount, 1, "计数与分组一致")
            t.equal(HistorySections([partial], query: "partial").attention.count, 1, "所有分区都可按 ID 检索")
            let many = (0..<81).map { i -> HistoryEntry in var e = good; e.id = "many-\(i)"; return e }
            t.equal(HistorySections(many).available.count, 81, "默认不静默截掉 60 条以后的配置")
            t.equal(HistorySections(many, limit: 3).available.count, 3, "显式数量限制仍有效")
        }
        h.runSuite("History.default list preserves import order across every state") { t in
            var good = entry("list-good", ts: 1)
            good.models = ["a", "b"]
            good.healthAt = 10
            good.modelProbeLog = ["a": [ProbePoint(t: 10, ms: 1, ok: true)],
                                  "b": [ProbePoint(t: 10, ms: 1, ok: true)]]
            var partial = good
            partial.id = "list-partial"; partial.ts = 2
            partial.modelProbeLog?["b"] = [ProbePoint(t: 10, ms: nil, ok: false)]
            var pending = good
            pending.id = "list-pending"; pending.ts = 3; pending.modelProbeLog = nil
            var quota = good
            quota.id = "list-quota"; quota.ts = 4; quota.health = "quota"
            var dead = good
            dead.id = "list-dead"; dead.ts = 5; dead.health = "dead"
            var disabled = good
            disabled.id = "list-disabled"; disabled.ts = 6; disabled.probeEnabled = false
            var deleted = good
            deleted.id = "list-deleted"; deleted.ts = 7; deleted.status = "deleted"
            let records = [good, dead, partial, disabled, pending, quota, deleted]
            let sections = HistorySections(records)
            let expected = [disabled.id, dead.id, quota.id, pending.id, partial.id, good.id]
            t.equal(sections.rows(for: .all).map(\.id), expected, "默认展示所有状态，新导入的禁用/失败/待验证也在前面")
            t.equal(sections.totalCount, 6, "总数不包含已删除记录")
            t.equal(sections.rows(for: .available).map(\.id), [good.id], "全部列表不改变可用性口径")
            t.equal(sections.rows(for: .attention).map(\.id), [partial.id])
            t.equal(sections.rows(for: .unverified).map(\.id), [pending.id])
            t.equal(sections.rows(for: .quota).map(\.id), [quota.id])
            t.equal(sections.rows(for: .dead).map(\.id), [dead.id])
            t.equal(sections.rows(for: .probeDisabled).map(\.id), [disabled.id])
            let partition = HistorySections.Filter.allCases.filter { $0 != .all }.flatMap { sections.rows(for: $0) }
            t.equal(Set(partition.map(\.id)), Set(expected), "所有状态筛选完整覆盖且互斥")
            t.equal(partition.count, sections.all.count, "记录不重复显示")
            let searched = HistorySections(records, query: "LIST-DISABLED a")
            t.equal(searched.all.map(\.id), [disabled.id], "搜索在所有状态中按多词匹配")
            t.equal(searched.totalCount, 6, "搜索不会把总数冒充匹配数")
            t.equal(HistorySections(records, query: " \n\t").all.map(\.id), expected, "纯空白搜索与全部一致")
            t.equal(HistorySections(records, query: "no-match").all.count, 0)
            t.equal(HistorySections(records, limit: 2).all.map(\.id), Array(expected.prefix(2)))
            t.expect(HistorySections(records, limit: -1).all.isEmpty, "负限制安全处理")
            t.expect(HistorySections([]).all.isEmpty, "空列表安全处理")
            var tied = good; tied.id = "list-a"
            t.equal(HistorySections([good, tied]).all.map(\.id), [tied.id, good.id], "相同导入时间保持稳定顺序")
            t.equal(HistorySections.Filter.all.title, "全部 Provider")
            let groups = sections.displayGroups()
            t.equal(groups.map(\.id), [.available, .attention, .probeDisabled, .unverified, .quota, .dead],
                    "默认恢复独立状态分组，异常记录直接展示")
            t.expect(groups.first(where: { $0.id == .attention })?.title == nil, "只移除需关注标题，记录仍保留")
            t.equal(groups.compactMap(\.title), ["已验证可用", "已禁用探测", "待验证", "额度耗尽", "探测失败"],
                    "可用、待验证、禁用、额度耗尽和失败标题均保留")
            let displayed = groups.flatMap(\.entries)
            t.equal(Set(displayed.map(\.id)), Set(expected), "默认分组完整覆盖所有未删除记录")
            t.equal(displayed.count, expected.count, "跨分组不重复显示")
            t.equal(groups.first(where: { $0.id == .available })?.entries.map(\.id), [good.id],
                    "全绿可用组不能混入失败、额度耗尽或未验证记录")
            t.equal(groups.first(where: { $0.id == .dead })?.entries.map(\.id), [dead.id],
                    "全红失败记录保留独立组")
            t.equal(sections.displayGroups(for: .quota).map(\.id), [.quota], "筛选仅保留对应分组")
            t.expect(sections.displayGroups(for: .attention).first?.title == nil, "异常筛选也不恢复需关注标题")
            t.equal(HistorySections(records, query: "list-dead").displayGroups().map(\.id), [.dead],
                    "搜索在各组生效且不生成空组")
            t.expect(HistorySections([]).displayGroups().isEmpty, "空列表不生成分组标题")
            let limitedGroups = HistorySections(records, limit: 2).displayGroups().flatMap(\.entries)
            t.equal(Set(limitedGroups.map(\.id)), Set(expected.prefix(2)), "分组遵守全部列表的总数量限制")
        }
        h.runSuite("History.rejects stale pool probe results") { t in
            let env = try TestEnv("hist-stale-pool-probe")
            defer { env.cleanup() }
            let store = HistoryStore()
            var tested = entry("stale-pool-probe", ts: 1)
            tested.key = nil
            tested.format = "cpa-multikey"
            tested.targets = ["cpa"]
            tested.model = "pool-model"
            tested.raw = "https://pool.example/v1\nsk-original-pool1111\nsk-rotated-pool2222"
            tested.poolKeys = ["sk-original-pool1111"]
            tested.healthAt = 10
            try store.append(tested)
            let cli = HistoryStore()
            guard var current = cli.find(idPrefix: tested.id) else { return t.expect(false, "fixture entry") }
            current.poolKeys = ["sk-rotated-pool2222"]
            try cli.update(current)
            tested.health = "dead"
            tested.modelProbeLog = ["pool-model": [ProbePoint(t: 20, ms: nil, ok: false)]]
            try store.mergeHealth([tested], at: 20)
            let saved = HistoryStore().find(idPrefix: tested.id)
            t.equal(saved?.raw, tested.raw, "池轮换时 raw 保持不变")
            t.equal(saved?.poolKeys, current.poolKeys, "旧探测不能恢复之前的凭据池")
            t.equal(saved?.health, "ok", "显式凭据池变化后拒绝旧探测结果")
            t.equal(saved?.healthAt, 10, "不写入旧配置的探测时间")
            t.expect(saved?.probeLog == nil && saved?.modelProbeLog == nil, "不添加旧池的探测点")
            current.health = "quota"
            try store.mergeHealth([current], at: 30)
            let latest = HistoryStore().find(idPrefix: tested.id)
            t.equal(latest?.health, "quota", "当前池的探测可以正常合并")
            t.equal(latest?.healthAt, 30, "当前池的探测时间可以前进")
            let encoded = try JSONEncoder().encode(current)
            t.equal(try JSONDecoder().decode(HistoryEntry.self, from: encoded).poolKeys,
                    current.poolKeys, "新字段序列化往返保留凭据池")
            var legacy = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
            legacy.removeValue(forKey: "poolKeys")
            let oldData = try JSONSerialization.data(withJSONObject: legacy)
            let decoded = try JSONDecoder().decode(HistoryEntry.self, from: oldData)
            t.expect(decoded.poolKeys == nil, "旧账本缺少字段时按 nil 兼容")
            t.equal(decoded.raw, current.raw, "旧账本保留恢复凭据用的原文")
        }
        h.runSuite("History.lock failure prevents writes") { t in
            let env = try TestEnv("hist-lock-refusal")
            defer { env.cleanup() }
            let store = HistoryStore()
            let lockPath = FileLock.lockPath(for: env.dir + "/home/history.json")
            try FileManager.default.createDirectory(atPath: lockPath, withIntermediateDirectories: true)
            do {
                try store.append(entry("lock-refused", ts: 1))
                t.expect(false, "无法获取文件锁时应报告失败")
            } catch {
                t.expect(true, "返回文件锁错误")
            }
            t.expect(!env.fileExists("home/history.json") && store.snapshot().isEmpty, "无锁时不修改磁盘或内存账本")
        }
        h.runSuite("History.failed writes restore all memory paths") { t in
            for operation in ["dedup", "probe", "model-probe", "batch"] {
                let env = try TestEnv("hist-rollback-\(operation)")
                defer { env.cleanup() }
                let store = HistoryStore()
                try store.append(entry("saved-entry", ts: 1))
                let originalFile = env.read("home/history.json")
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let originalMemory = try encoder.encode(store.snapshot())
                let corrupted = #"{"items":["#
                env.write("home/history.json", corrupted)
                do {
                    switch operation {
                    case "dedup":
                        _ = try store.appendDedupByKey(entry("unsaved-entry", ts: 2))
                    case "probe":
                        try store.appendProbePoint(id: "saved-entry", ok: false, ms: 20, cpa: nil, at: 2)
                    case "model-probe":
                        try store.appendModelProbePoints(id: "saved-entry", points: ["model": ProbePoint(t: 2, ms: 20, ok: false)])
                    default:
                        var changed = store.snapshot()[0]
                        changed.note = "unsaved edit"
                        try store.updateAll([changed])
                    }
                    t.expect(false, "\(operation) 应报告写入失败")
                } catch {
                    t.contains(error.localizedDescription, "保留原文件", "\(operation) 报告损坏账本")
                }
                t.expect(try encoder.encode(store.snapshot()) == originalMemory, "\(operation) 写入失败后恢复完整内存快照")
                t.equal(env.read("home/history.json"), corrupted, "\(operation) 保留磁盘原文")
                env.write("home/history.json", originalFile)
                try store.append(entry("retry-entry", ts: 3))
                let recovered = HistoryStore().snapshot()
                t.expect(recovered.count == 2 && recovered.first(where: { $0.id == "saved-entry" })?.note == nil
                         && recovered.allSatisfy { $0.probeLog == nil && $0.modelProbeLog == nil },
                         "\(operation) 后续保存不带入失败操作的数据")
            }
        }
        h.runSuite("History.refuses to overwrite unreadable ledger") { t in
            let env = try TestEnv("hist-invalid-write")
            defer { env.cleanup() }
            let store = HistoryStore()
            try store.append(entry("before-damage", ts: 1))
            let corrupted = #"{"items":["#
            env.write("home/history.json", corrupted)
            do {
                try store.append(entry("unsaved", ts: 2))
                t.expect(false, "损坏的原账本不得被覆盖")
            } catch {
                t.contains(error.localizedDescription, "保留原文件", "告知账本未覆盖")
            }
            t.equal(env.read("home/history.json"), corrupted, "保留磁盘数据供恢复")
            t.equal(store.snapshot().map(\.id), ["before-damage"], "保存失败不在内存伪造成功")
        }
        h.runSuite("History.rejects stale probe results") { t in
            let env = try TestEnv("hist-stale-probe")
            defer { env.cleanup() }
            let store = HistoryStore()
            var old = entry("stale-probe", ts: 1)
            old.model = "old-model"
            old.healthAt = 10
            try store.append(old)
            let cli = HistoryStore()
            guard var current = cli.find(idPrefix: old.id) else { return t.expect(false, "fixture entry") }
            current.key = "sk-rotated-fixture"
            current.model = "new-model"
            current.healthAt = 30
            try cli.update(current)
            old.health = "dead"
            old.modelProbeLog = ["old-model": [ProbePoint(t: 20, ms: nil, ok: false)]]
            try store.mergeHealth([old], at: 20)
            let saved = HistoryStore().find(idPrefix: old.id)
            t.equal(saved?.health, "ok", "旧密钥的探测不能标记新密钥失效")
            t.equal(saved?.healthAt, 30, "迟到的结果不能回退检测时间")
            t.expect(saved?.probeLog == nil && saved?.modelProbeLog == nil, "不添加旧模型的失败记录")
        }
        h.runSuite("History.availability semantics") { t in
            var e = entry("availability", ts: 1)
            t.equal(e.availability, .unverified, "没有验证记录显示灰色")
            e.healthAt = 2
            t.equal(e.availability, .available, "探测通过才显示可用")
            e.failStreak = 1
            t.equal(e.availability, .retry, "防抖待复测不是可用")
            t.equal(HistorySections([e]).okCount, 0, "不计入可用横幅")
            e.health = "quota"
            t.equal(e.availability, .quota, "额度用尽与认证失败分开")
            e.health = "err"
            t.equal(e.availability, .error, "探测失败明确呈现")
            e.healthDetail = "拒绝 " + (e.key ?? "")
            t.expect(!e.richTooltip.contains(e.key ?? ""), "整行悬停不会回显密钥")
            t.contains(e.richTooltip, e.availability.label, "圆点和整行悬停使用同一状态")
            e.format = "dsh-only"
            t.equal(e.availability, .dshOnly, "仅 DSH 验证")
        }
        h.runSuite("History.CPA chain failures affect availability and uptime") { t in
            var e = entry("cpa-monitor-status", ts: 1)
            e.health = "ok"
            e.healthAt = 10
            e.targets = ["cpa"]
            e.viaCPAOk = false
            e.viaCPAAt = 10
            t.expect(!e.healthColor.ok, "已知 CPA 链路失败不能显示 provider 绿点")
            t.equal(HistorySections([e]).okCount, 0, "链路失败不计入可用数量")
            t.equal(HistorySections([e]).warnCount, 1, "链路失败仍计入异常横幅")
            t.contains(e.availability.label, "CPA", "明确区分上游可用与 CPA 链路失败")
            let points = [ProbePoint(t: 9, ms: 10, ok: true, cpa: true),
                          ProbePoint(t: 10, ms: 10, ok: true, cpa: false)]
            e.probeLog = points
            e.modelProbeLog = ["fixture-model": points]
            t.equal(e.uptimePercent, 50, "总览通过率与实际链路一致")
            t.equal(e.modelUptimes["fixture-model"], 50, "模型通过率与格子颜色一致")
            e.targets = []
            t.expect(e.healthColor.ok, "已经移除 CPA 目标时旧 CPA 结果不影响直连状态")
            e.targets = ["cpa"]
            e.viaCPAOk = nil
            t.equal(e.availability, .chainUnverified, "没测 CPA 如实显示待验证")
            e.probeLog = [ProbePoint(t: 11, ms: nil, ok: true)]
            t.equal(e.uptimePercent, 100, "未测链路的直连通过率保持原语义")
        }
        h.runSuite("History.protocol compatibility") { t in
            let env = try TestEnv("hist-protocol")
            defer { env.cleanup() }
            var e = entry("protocol", ts: 1)
            let legacy = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(e))
            t.expect(legacy.apiStyle == nil, "旧账本缺少协议字段仍可读取")
            e.apiStyle = "anthropic"
            let store = HistoryStore()
            try store.append(e)
            t.equal(HistoryStore().snapshot().first?.apiStyle, "anthropic", "协议跨实例保存")
            e.apiStyle = "openai"
            try store.mergeHealth([e], at: 2)
            t.equal(HistoryStore().snapshot().first?.apiStyle, "openai", "巡检更新协议")
        }
        h.runSuite("History.sections mutually exclusive") { t in
            var dead = entry("dead", ts: 3)
            dead.health = "dead"
            dead.models = ["m"]
            dead.modelProbeLog = ["m": [ProbePoint(t: 1, ms: nil, ok: false)]]
            var quota = dead
            quota.id = "quota"; quota.health = "ok"; quota.ts = 2
            var good = entry("good", ts: 1)
            good.healthAt = 1
            quota.healthAt = 2
            let sections = HistorySections([good, quota, dead])
            t.equal(sections.dead.map(\.id), ["dead", "quota"], "认证失败和已选模型全失败归探测失败")
            t.expect(sections.quota.isEmpty, "没有额度证据不能归额度耗尽")
            t.equal(sections.available.map(\.id), ["good"], "可用区互斥")
            t.equal(sections.okCount, 1, "横幅统计一致")
            let searched = HistorySections([good, quota, dead], query: "P-GOOD\tx.com")
            t.equal(searched.available.map(\.id), ["good"], "大小写与空白分词")
            t.equal(searched.okCount, 1, "全局统计不受搜索影响")
            t.expect(HistorySections([good], limit: 0).available.isEmpty, "零限制")
        }

        h.runSuite("History.first external creation") { t in
            let env = try TestEnv("hist-first-create")
            defer { env.cleanup() }
            let reader = HistoryStore()
            let writer = HistoryStore()
            try writer.append(entry("first-external", ts: 1))
            t.equal(reader.snapshot().first?.id, "first-external", "读取首次由 CLI 创建的文件")
        }

        h.runSuite("History.probe append preserves external changes") { t in
            let env = try TestEnv("hist-probe-external")
            defer { env.cleanup() }
            let app = HistoryStore()
            try app.append(entry("external-probe", ts: 1))
            let cli = HistoryStore()
            var edited = cli.snapshot()[0]
            edited.note = "CLI note"
            edited.models = ["new-model"]
            try cli.update(edited)
            try cli.appendProbePoint(id: edited.id, ok: true, ms: 10, cpa: nil, at: 10)
            try app.appendProbePoint(id: edited.id, ok: false, ms: nil, cpa: nil, at: 11)
            let saved = HistoryStore().snapshot()[0]
            t.equal(saved.note, "CLI note", "追加 key 探测保留外部备注")
            t.equal(saved.models, ["new-model"], "追加 key 探测保留外部模型")
            t.equal(saved.probeLog?.map(\.t), [10, 11], "合并两个实例追加的 key 探测点")
            try cli.appendModelProbePoints(id: edited.id, points: ["m": ProbePoint(t: 12, ms: 1, ok: true)])
            try app.appendModelProbePoints(id: edited.id, points: ["m": ProbePoint(t: 13, ms: 1, ok: false)])
            let modelSaved = HistoryStore().snapshot()[0]
            t.equal(modelSaved.modelProbeLog?["m"]?.map(\.t), [12, 13], "合并两个实例追加的模型探测点")
            t.equal(modelSaved.note, "CLI note", "追加模型探测保留外部备注")
        }

        h.runSuite("History.probe timestamps persist") { t in
            let env = try TestEnv("hist-probe-time")
            defer { env.cleanup() }
            let store = HistoryStore()
            var e = entry("probe", ts: 1)
            try store.append(e)
            e = store.snapshot()[0]
            e.updatedAt = 1
            try store.updateAll([e])
            try store.appendProbePoint(id: e.id, ok: true, ms: 1, cpa: nil, at: 100)
            t.expect((HistoryStore().snapshot()[0].updatedAt ?? 0) > 1, "探测时间在落盘前更新")
            e = store.snapshot()[0]
            e.updatedAt = 1
            try store.updateAll([e])
            try store.appendModelProbePoints(id: e.id, points: ["m": ProbePoint(t: 101, ms: 2, ok: true)])
            t.expect((HistoryStore().snapshot()[0].updatedAt ?? 0) > 1, "模型探测时间在落盘前更新")
        }

        h.runSuite("History.health preserves external edits") { t in
            let env = try TestEnv("hist-health-external")
            defer { env.cleanup() }
            let store = HistoryStore()
            try store.append(entry("health-external", ts: 1))
            var pending = store.snapshot()[0]
            let cli = HistoryStore()
            var edited = cli.snapshot()[0]
            edited.note = "CLI 新备注"
            edited.models = ["new-model"]
            edited.status = "deleted"
            try cli.update(edited)
            pending.health = "dead"
            try store.mergeHealth([pending], at: 200)
            let saved = HistoryStore().snapshot()[0]
            t.equal(saved.note, "CLI 新备注", "扫描不得回滚外部备注")
            t.equal(saved.models, ["new-model"], "扫描不得回滚外部模型")
            t.equal(saved.status, "deleted", "扫描不得复活已删除条目")
            edited.status = "active"
            try cli.update(edited)
            try store.mergeHealth([pending], at: 201)
            t.equal(store.find(idPrefix: pending.id)?.health, "ok", "旧模型的探测结果不写回")
            pending.models = edited.models
            try store.mergeHealth([pending], at: 202)
            let active = HistoryStore().snapshot()[0]
            t.equal(active.note, "CLI 新备注", "活跃条目也保留外部备注")
            t.equal(active.models, ["new-model"], "活跃条目也保留外部模型")
            t.equal(active.health, "dead", "合并新的探测结果")
        }

        h.runSuite("History") { t in
            let env = try! TestEnv("hist")
            defer { env.cleanup() }
            let hist = HistoryStore()

            // append / snapshot / find
            try! hist.append(entry("aaaaaaaa-1111-2222-3333-444444444444", ts: 100))
            try! hist.append(entry("bbbbbbbb-1111-2222-3333-444444444444", ts: 200))
            t.equal(hist.snapshot().count, 2, "append 2 条")
            t.equal(hist.find(idPrefix: "aaaa")?.id, "aaaaaaaa-1111-2222-3333-444444444444", "前缀查找")
            t.expect(hist.find(idPrefix: "zzzz") == nil, "无匹配返回 nil")
            t.equal(hist.lastURL(), "https://x.com/v1", "lastURL")

            // update 修改字段
            var e = hist.find(idPrefix: "aaaa")!
            e.health = "dead"
            e.healthDetail = "401"
            try! hist.update(e)
            t.equal(hist.find(idPrefix: "aaaa")?.health, "dead", "update 生效")

            // findActiveByKey
            t.expect(hist.findActiveByKey("sk-bbbbbbbb-1111-2222-3333-444444444444") != nil, "按 key 找 active")
            var inact = hist.find(idPrefix: "bbbb")!
            inact.status = "error"
            try! hist.update(inact)
            t.expect(hist.findActiveByKey("sk-bbbbbbbb-1111-2222-3333-444444444444") == nil, "非 active 不命中")

            // ---- 批量更新 updateAll(健康扫描路径):多条一次落盘,未命中 id 静默跳过 ----
            var a1 = hist.find(idPrefix: "aaaa")!
            a1.health = "ok"
            let missing = entry("ffffffff-1111-2222-3333-444444444444", ts: 999)  // 不在库内
            try! hist.updateAll([a1, missing])
            t.equal(hist.find(idPrefix: "aaaa")?.health, "ok", "updateAll 命中更新")
            t.expect(hist.find(idPrefix: "ffff") == nil, "updateAll 未命中静默跳过")
            // 落盘后跨实例可见(证明确实持久化了一次)
            let histForUpdate = HistoryStore()
            t.equal(histForUpdate.find(idPrefix: "aaaa")?.health, "ok", "updateAll 已落盘")

            // ---- 竞态场景:CLI(另一进程)删除后 app 内存过期 ----
            // 模拟:app 内存里仍有 aaaa;文件已被 CLI 删除 aaaa 并新增 cccc
            var appMem = hist.find(idPrefix: "aaaa")!
            try! hist.save()  // 此刻文件=内存=[aaaa(dead), bbbb(error)]
            // 另一个"进程"直接改文件:删 aaaa,加 cccc
            struct W: Codable { var items: [HistoryEntry] }
            let fileItems = try! JSONDecoder().decode(W.self, from: Data(contentsOf: URL(fileURLWithPath: env.dir + "/home/history.json")))
            let cliItems = fileItems.items.filter { $0.id.hasPrefix("aaaa") == false } + [entry("cccccccc-1111-2222-3333-444444444444", ts: 300)]
            let data = try! JSONEncoder().encode(W(items: cliItems))
            try! data.write(to: URL(fileURLWithPath: env.dir + "/home/history.json"))
            // app 内存未感知,仍含 aaaa;app 再次 save
            _ = appMem
            try! hist.append(entry("dddddddd-1111-2222-3333-444444444444", ts: 400))
            // 期望:CLI 删除的 aaaa 不复活,CLI 新增的 cccc 保留,app 新增的 dddd 在
            let after = hist.snapshot()
            t.expect(!after.contains { $0.id.hasPrefix("aaaa") }, "CLI 删除不复活(竞态修复)")
            t.expect(after.contains { $0.id.hasPrefix("cccc") }, "CLI 新增保留")
            t.expect(after.contains { $0.id.hasPrefix("dddd") }, "app 新增保留")
            t.expect(after.contains { $0.id.hasPrefix("bbbb") }, "共存的旧条目保留")
            t.expect(after.first?.id.hasPrefix("dddd") == true, "按 ts 降序")

            // ---- 回归:常驻 app 感知 CLI 外部写入(mtime 变化触发重载) ----
            // 旧逻辑 snapshot 只读内存,CLI 新增条目要等 app 自己 save 才出现
            let live = HistoryStore()  // 新实例=模拟运行中的 app,加载当前文件(不含 eeee)
            t.expect(!live.snapshot().contains { $0.id.hasPrefix("eeee") }, "初始无 eeee")
            struct W2: Codable { var items: [HistoryEntry] }
            let cur = try! JSONDecoder().decode(W2.self, from: Data(contentsOf: URL(fileURLWithPath: env.dir + "/home/history.json")))
            let extData = try! JSONEncoder().encode(W2(items: cur.items + [entry("eeeeeeee-1111-2222-3333-444444444444", ts: 500)]))
            try! extData.write(to: URL(fileURLWithPath: env.dir + "/home/history.json"))
            t.expect(live.snapshot().contains { $0.id.hasPrefix("eeee") }, "外部写入后 snapshot 立即可见(mtime 重载)")
        }

        h.runSuite("History.applyCap 不裁 active 孤儿") { t in
            // 回归:旧实现 prefix(500) 无差别丢最旧,会把仍持有 cc-switch/CPA/Grok 产物的
            // active 条目裁掉 → 外部产物瞬间无人认领(删不掉、对账不认领的孤儿)。
            // 构造 501 条:500 active(带 target)+ 1 deleted(最旧)。
            var items: [HistoryEntry] = []
            for i in 0..<500 {
                var e = entry(String(format: "act-%03d-1111-2222-333344444444", i), ts: TimeInterval(1000 + i))
                e.targets = ["ccswitch-opencode"]
                items.append(e)
            }
            var dead = entry("del-000-1111-2222-333344444444", ts: 1)   // 最旧且 deleted
            dead.status = "deleted"
            dead.targets = []
            items.append(dead)
            items.sort { $0.ts > $1.ts }
            let capped = HistoryStore.applyCap(items)
            t.equal(capped.count, 500, "501→500 裁掉一条")
            t.expect(!capped.contains { $0.id.hasPrefix("del-000") }, "优先裁 deleted 条目,active 全保")
            t.expect(capped.allSatisfy { $0.status == "active" }, "500 条全为 active")
            // 结果必须仍按 ts 降序(不破坏 list/snapshot/UI 顺序)
            t.expect(capped.first!.id.hasPrefix("act-499"), "保序:最新在首")
            t.expect(capped.last!.ts < capped.first!.ts, "ts 严格降序未被 active 优先打乱")
            // 全 active 超限时软超限(不制造孤儿),而不是硬裁到 500
            var allActive: [HistoryEntry] = []
            for i in 0..<505 {
                var e = entry(String(format: "aa-%04d-1111-2222-333344444444", i), ts: TimeInterval(2000 + i))
                e.targets = ["cpa"]
                allActive.append(e)
            }
            allActive.sort { $0.ts > $1.ts }
            let soft = HistoryStore.applyCap(allActive)
            t.equal(soft.count, 505, "全 active 时宁可软超限也不裁(不制造孤儿)")
        }
    }
}
