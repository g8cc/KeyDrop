import KeyDropCore
import AppKit
import SwiftUI
import UserNotifications

/// 把可能长时间阻塞的同步调用挪出 Swift 协作线程池。协作池宽度 ≈ CPU 核数,
/// pickModels 等待用户(最长 120s)/健康扫描(数分钟)/真伪鉴定(7×40s)各占死
/// 一个就会饿死其它 detached 任务;GCD 工作线程按需创建,可安全阻塞。
/// 取消语义:外层 Task 取消后 GCD 闭包仍会跑完(与 Task.detached 相同的取舍)。
func runOffPool<T>(qos: DispatchQoS.QoSClass = .userInitiated, _ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global(qos: qos).async {
            do { cont.resume(returning: try work()) }
            catch { cont.resume(throwing: error) }
        }
    }
}

/// 真伪鉴定结果弹窗:每模型结论一览 + 逐模型鉴定按钮 + 最近一次明细。
/// v1.4.58 曾声称"结果弹窗展示"但 verifySheetShown 从未挂载——结果无处可看,
/// 只剩盾形图标的颜色(真实反馈:不知道绿黄是什么意思、多模型分不清谁真谁假)
struct VerifyReportSheet: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("真伪鉴定").font(.headline)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            Text("能力阶梯实测:随机算术/字母计数/排名逻辑题,程序判定答案,每次新题不可背 —— 非指纹检测。绿=实测达旗舰级;黄=实测中端/基础级(疑似模型替换/降级);红=基础任务失败(网关异常或非模型响应)。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let id = state.verifySheetID, let entry = state.core.history.presentationSnapshot().first(where: { $0.id == id }) {
                let models = (entry.models ?? (entry.model.map { [$0] } ?? []))
                if models.count > 1 {
                    Text("逐模型结论(点「鉴定」实测该模型,约 1-3 分钟):")
                        .font(.system(size: 11, weight: .semibold))
                }
                ForEach(models, id: \.self) { m in
                    HStack {
                        Text(m)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if let v = entry.verifyVerdicts?[m] {
                            Text(v)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(VerifyPresentation.color(v) ?? .secondary)
                        }
                        Button(state.verifyingModel == m ? "鉴定中…" : (entry.verifyVerdicts?[m] == nil ? "鉴定" : "重鉴定")) {
                            state.doVerify(id, model: m)
                        }
                        .buttonStyle(.borderless)
                        .disabled(state.verifyingModel != nil)
                    }
                }
                Divider()
                ScrollView {
                    if let lines = state.verifyReports[id], !lines.isEmpty {
                        Text(lines.joined(separator: "\n"))
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("明细将在鉴定完成后显示(重启 KeyDrop 后明细不保留,结论保留)。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                Text("条目不存在")
            }
        }
        .padding(16)
        .frame(width: 480, height: 440)
    }
}

/// 真伪鉴定的展示语义(颜色映射与 tooltip),行视图与弹窗共用
enum VerifyPresentation {
    static let actionLabel = "真伪鉴定"
    /// 绿=实测旗舰级相符 · 黄=实测中端/基础级(疑似降级/替换) · 红=基础任务失败
    static func color(_ verdict: String?) -> Color? {
        guard let verdict, !verdict.isEmpty else { return nil }
        if verdict.hasPrefix("旗舰级") { return Color(red: 0.22, green: 0.58, blue: 0.40) }
        if verdict.hasPrefix("异常") { return Color(red: 0.86, green: 0.28, blue: 0.24) }
        return Color(red: 0.85, green: 0.55, blue: 0.15)
    }

    static func tooltip(entry: HistoryEntry, latest: String?) -> String {
        var lines: [String] = []
        if !entry.isProbeEnabled { lines.append("此 provider 已禁用探测；下方仅为历史鉴定结果") }
        lines.append("真伪鉴定 = 能力阶梯实测:随机算术/字母计数/排名逻辑题,程序判定答案,每次新题不可背(非指纹检测)")
        if let vv = entry.verifyVerdicts, !vv.isEmpty {
            for (m, v) in vv.sorted(by: { $0.key < $1.key }) {
                lines.append("\(m): \(v)")
            }
        } else if let latest, !latest.isEmpty {
            lines.append("上次鉴定(未记录模型): \(latest)")
        } else {
            lines.append("尚未鉴定")
        }
        lines.append("绿=实测达旗舰级 · 黄=实测中端/基础级(疑似模型替换/降级) · 红=基础任务失败(网关异常或非模型响应)")
        lines.append("鉴定结果只反映模型能力；可用性与 CPA 链路请点「可用性重测」验证")
        lines.append("点击打开鉴定面板(自动鉴定未测模型)")
        return lines.joined(separator: "\n")
    }
}

final class AppState: ObservableObject {
    deinit {
        // 卫生清理:timer 不 invalidate 会留在 runloop 空转;task 不 cancel 会延迟触发 weak no-op
        healthTimer?.invalidate()
        webdavTimer?.invalidate()
        statusClearTask?.cancel()
    }

    @Published var input = ""
    @Published var importAllowProbes = true
    @Published var statusText = ""
    @Published var statusOK = true
    @Published var historyVersion = 0
    @Published var historyQuery = ""
    @Published var historyFilter: HistorySections.Filter = .all
    @Published var refreshingID: String?
    @Published private(set) var probeChangingIDs: Set<String> = []
    @Published var isBusy = false
    @Published var busyLabel = ""
    @Published private(set) var importCanCancel = false
    private var importOperation: ImportOperation?
    private var importID: UUID?
    @Published var modelPickerShown = false
    @Published var modelPickerOptions: [String] = []
    @Published var modelPickerPreselected: Set<String> = []
    private var modelPickerResult: (([String]) -> Void)?
    private var modelPickerID: UUID?
    @Published var clashPreviewShown = false
    @Published var clashPreviewProxies: [ClashProxy] = []
    /// 预览弹窗里被勾选的节点下标。默认全选,但用户可以只留自己要的几个
    @Published var clashSelected: Set<Int> = []
    @Published var useCC: Bool
    @Published var useGrok: Bool
    @Published var useCPA: Bool
    @Published var useDSH: Bool
    @Published var useMagpie: Bool
    @Published var proxyText: String
    /// 顶栏「代理」下拉的候选端口(在听的排前面),面板出现时后台探测
    @Published var proxyCandidates: [Core.ProxyCandidate] = []
    @Published var proxyProbing = false
    @Published var highlightID: String?
    @Published var highlightPulse = 0
    @Published var helpShown = false
    /// CPA 管理 API 配置 sheet(密钥走 prefs.cpaManagementKey,API 模式根治文稿弹窗)
    @Published var cpaAPISheetShown = false
    @Published var cpaAPIKeyInput = ""
    @Published var cpaAPIBaseInput = ""
    @Published var cpaAPIStatus = ""
    @Published var cpaAPIOk = false
    /// 监控图 sheet 当前展示的条目 ID(nil=关闭)

    @Published var updateState: Updater.State = .idle
    @Published var updateSheetShown = false
    @Published var settingsShown = false
    @Published var editShown = false
    @Published var editTarget: HistoryEntry?
    @Published var editModelsText = ""
    @Published var editNameText = ""
    @Published var editKeyText = ""
    @Published var editNoteText = ""
    @Published var syncing = false
    /// 真伪鉴定:进行中的条目 id + 最近一次鉴定结论(id → verdict)
    @Published var verifyingID: String?
    @Published var verifyVerdicts: [String: String] = [:]
    @Published var verifyReports: [String: [String]] = [:]
    @Published var verifySheetShown = false
    /// 当前打开鉴定弹窗的条目 id
    @Published var verifySheetID: String? = nil
    /// 正在鉴定的模型(弹窗内按钮进度用)
    @Published var verifyingModel: String? = nil
    private var statusClearTask: DispatchWorkItem?
    private var healthTimer: Timer?
    private var webdavTimer: Timer?

    let core = Core.shared

    init() {
        useCC = Prefs.shared.useCC
        useGrok = Prefs.shared.useGrok
        useCPA = Prefs.shared.useCPA
        useDSH = Prefs.shared.useDSH
        useMagpie = Prefs.shared.useMagpie
        proxyText = Prefs.shared.proxy
        cpaAPIKeyInput = Prefs.shared.cpaManagementKey ?? ""
        cpaAPIBaseInput = Prefs.shared.cpaAPIBase ?? ""
        // WebDAV 自动同步定时器(每 30 分钟 + 启动后 15 秒各一轮;
        // 推送/拉取开关各自控制是否实际动作,见 webdavAutoSyncTick)
        webdavTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.webdavAutoSyncTick()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.webdavAutoSyncTick()
        }
    }

    func doAdd() {
        let raw = input
        guard !isBusy else { return }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setStatus("请先粘贴内容", ok: false)
            return
        }

        // 仅当「有效行几乎都是代理链接」时走 Clash,避免混贴 key 被误吞
        if Self.looksLikeClashOnly(raw) {
            let proxies = Core.parseClashProxies(raw: raw)
            if !proxies.isEmpty {
                input = ""
                openClashPreview(proxies)
                return
            }
        }

        // 单行订阅链接也不依赖 cc/cpa
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let maybeSub = !trimmed.contains("\n")
            && (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"))
            && !trimmed.contains(" ")
        if maybeSub {
            let operation = beginImport()
            isBusy = true
            busyLabel = "拉取订阅…"
            setStatus("正在拉取订阅…", ok: true)
            Task { @MainActor in
                let proxies = try? await runOffPool {
                    try Core.fetchSubscriptionProxies(url: trimmed, operation: operation)
                }
                if operation.isCancelled {
                    finishImport()
                    setStatus("已取消导入", ok: true)
                    return
                }
                if let list = proxies, !list.isEmpty {
                    finishImport()
                    input = ""
                    openClashPreview(list)
                    setStatus("检测到订阅,请确认导入", ok: true)
                    return
                }
                // 回退到普通 key 导入:busy 标志不归还,直接传递给 continueAddKey。
                // 「先复位再重取」之间是一次 main-actor 挂起点,用户此瞬间点删除/刷新
                // 会与随后的导入并发跑(或让导入被 guard 静默吞掉)
                await self.continueAddKey(raw: raw, assumeBusy: true)
            }
            return
        }

        Task { @MainActor in
            await continueAddKey(raw: raw)
        }
    }

    private static func looksLikeClashOnly(_ raw: String) -> Bool {
        let lines = raw.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        // 与 Core.add 一致:只统计能真正解析的代理行,socks5 等不支持的协议不算
        let proxyCount = lines.filter { Parser.parseProxyURL($0) != nil }.count
        return proxyCount > 0 && proxyCount * 2 >= lines.count
    }

    private func beginImport() -> ImportOperation {
        let id = UUID()
        importID = id
        importCanCancel = true
        let operation = ImportOperation { [weak self] stage in
            DispatchQueue.main.async {
                guard let self, self.importID == id, self.importOperation?.isCancelled == false else { return }
                switch stage {
                case .fetchingSubscription: self.busyLabel = "拉取订阅…"
                case .parsing: self.busyLabel = "解析内容…"
                case .verifying: self.busyLabel = "验证接口…"
                case .choosingModels: self.busyLabel = "等待选择模型…"
                case .writing:
                    self.busyLabel = "写入配置…"
                    self.importCanCancel = false
                }
            }
        }
        importOperation = operation
        return operation
    }

    func cancelImport() {
        guard importOperation?.cancel() == true else { return }
        importCanCancel = false
        busyLabel = "正在取消…"
        modelPickerResult?([])
    }

    private func finishImport() {
        importID = nil
        importOperation = nil
        importCanCancel = false
        isBusy = false
        busyLabel = ""
    }

    @MainActor
    func continueAddKey(raw: String, assumeBusy: Bool = false, dshOnly: Bool = false) async {
        if !dshOnly && !useCC && !useGrok && !useCPA && !useDSH && !useMagpie {
            if assumeBusy { finishImport() }
            setStatus("请先开启 cc-switch、Magpie、Grok Build、CPA 或 DeepSeek Harness 写入目标", ok: false)
            return
        }
        guard assumeBusy || !isBusy else { return }
        let allowProbes = importAllowProbes
        let operation = (assumeBusy ? importOperation : nil) ?? beginImport()
        isBusy = true
        busyLabel = "解析内容…"
        setStatus("正在导入…", ok: true)
        defer { finishImport() }
        do {
            let outcome = try await runOffPool { () throws -> AddOutcome in
                if dshOnly { return try Core.shared.addDSHOnly(raw: raw, operation: operation) }
                return try Core.shared.add(
                    raw: raw,
                    ccOverride: Prefs.shared.useCC,
                    grokOverride: Prefs.shared.useGrok,
                    cpaOverride: Prefs.shared.useCPA,
                    dshOverride: Prefs.shared.useDSH,
                    magpieOverride: Prefs.shared.useMagpie,
                    operation: operation, allowProbes: allowProbes
                ) { options in
                    self.pickModelsSync(options, operation: operation)
                }
            }
            input = ""
            setStatus(outcome.lines.joined(separator: "\n"), ok: outcome.ok)
            revealHistoryEntry(outcome.entry.id)
            notify(summary: outcome.ok ? "KeyDrop 添加成功" : "KeyDrop 部分失败",
                   body: outcome.lines.joined(separator: "\n"))
        } catch where error is CancellationError || operation.isCancelled {
            setStatus("已取消导入", ok: true)
        } catch {
            let msg = error.localizedDescription
            AppLog.error("导入失败: \(msg)")
            if case ParseError.duplicate(let id, _) = error {
                revealHistoryEntry(id)
                setStatus("失败: \(msg)", ok: false)
            } else if msg.contains("已取消") {
                setStatus("已取消", ok: true)
            } else {
                setStatus("失败: \(msg)", ok: false)
            }
        }
    }

    func importDSHOnly() {
        let raw = input
        Task { @MainActor in
            await continueAddKey(raw: raw, dshOnly: true)
        }
    }

    private func pickModelsSync(_ options: [String], operation: ImportOperation? = nil) -> [String] {
        let id = UUID()
        let sem = DispatchSemaphore(value: 0)
        var result: [String] = []
        DispatchQueue.main.async {
            guard operation?.isCancelled != true else { sem.signal(); return }
            self.modelPickerID = id
            self.modelPickerOptions = options
            // 单选项(如解析到的模型验证失败回退)自动预选,用户只需确认
            self.modelPickerPreselected = options.count == 1 ? Set(options) : []
            self.modelPickerResult = { picked in
                guard self.modelPickerID == id else { return }
                self.modelPickerID = nil
                result = picked
                self.modelPickerShown = false
                self.modelPickerResult = nil
                sem.signal()
            }
            self.modelPickerShown = true
        }
        if sem.wait(timeout: .now() + 120) == .timedOut {
            // 120s:模型选择器没有用户响应时尽快放弃,
            // 避免后台线程和信号量被长时间占用(原先 300s 太久)
            DispatchQueue.main.async {
                guard self.modelPickerID == id else { return }
                self.modelPickerID = nil
                self.modelPickerShown = false
                self.modelPickerResult = nil
            }
            return []
        }
        return result
    }

    func confirmModelPicker(_ picked: [String]) {
        modelPickerResult?(picked)
    }

    func cancelModelPicker() {
        guard let resolve = modelPickerResult else { return }
        if importOperation != nil {
            cancelImport()
        } else {
            resolve([])
        }
    }

    /// Sheet 手势关闭时确保释放等待中的信号量
    func handleModelPickerDismiss() {
        if !modelPickerShown {
            cancelModelPicker()
        }
    }

    func handleClashPreviewDismiss() {
        if clashPreviewShown == false {
            clashPreviewProxies = []
            clashSelected = []
        }
    }

    /// 导入成功、部分成功及重复导入共用定位逻辑，避免被旧搜索或状态筛选隐藏。
    @MainActor
    func revealHistoryEntry(_ id: String) {
        historyQuery = ""
        historyFilter = .all
        historyVersion += 1
        highlightID = id
        highlightPulse += 1
    }

    /// 节点能不能真正写进 Clash 配置:缺 server/port/uuid 任一项都会被 ClashWriter 拒
    /// (判定放在 Core,和勾选过滤一起测)
    static func clashNodeValid(_ p: ClashProxy) -> Bool { Core.clashNodeValid(p) }

    /// 打开节点预览:默认勾上全部有效节点(无效节点勾了也导不进去),
    /// 但用户常常只想留其中几个 —— 订阅链接动辄上百节点
    func openClashPreview(_ proxies: [ClashProxy]) {
        clashPreviewProxies = proxies
        clashSelected = Set(proxies.enumerated()
            .filter { Core.clashNodeValid($0.element) }
            .map(\.offset))
        clashPreviewShown = true
    }

    func doDelete(_ id: String) {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "删除中…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                let msg = try await runOffPool {
                    try Core.shared.delete(entryIDPrefix: id)
                }
                setStatus(msg, ok: true)
                historyVersion += 1
                highlightID = nil
            } catch {
                setStatus("删除失败: \(error.localizedDescription)", ok: false)
                historyVersion += 1
                highlightID = nil
            }
        }
    }

    func doAddClashProxies() {
        let all = clashPreviewProxies
        let chosen = clashSelected
        clashPreviewShown = false
        clashPreviewProxies = []
        clashSelected = []
        guard !all.isEmpty else {
            setStatus("没有可导入的节点", ok: false)
            return
        }
        // 只写勾选的:按订阅链接动辄上百节点,全灌进 Clash 等于塞一堆没在用的配置
        let valid = Core.chosenClashProxies(all, selected: chosen)
        guard !valid.isEmpty else {
            setStatus(chosen.isEmpty ? "未勾选任何节点" : "节点无效(缺少 server/port/uuid)", ok: false)
            return
        }
        isBusy = true
        busyLabel = "导入 Clash…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                let r = try await runOffPool {
                    let r = try Core.addClashProxies(valid)
                    let entry = HistoryEntry(
                        id: UUID().uuidString.lowercased(),
                        ts: Date().timeIntervalSince1970,
                        raw: valid.map { $0.name }.joined(separator: "\n"),
                        format: "clash",
                        name: nil,
                        url: nil,
                        model: nil,
                        key: nil,
                        keyMasked: "\(valid.count) 个节点",
                        targets: ["clash"],
                        ccProviderID: nil, ccRenamedFrom: nil, ccRenamedTo: nil,
                        cpaConfigPath: nil, status: "active",
                        clashFile: r.fileName
                    )
                    try Core.shared.history.append(entry)
                    var lines = [r.message]
                    do { try Core.shared.prefs.save() }
                    catch { lines.append("⚠ 偏好保存失败: \(error.localizedDescription)") }
                    return (message: lines.joined(separator: "\n"), id: entry.id)
                }
                setStatus(r.message, ok: true)
                revealHistoryEntry(r.id)
            } catch {
                setStatus("Clash 导入失败: \(error.localizedDescription)", ok: false)
            }
        }
    }

    /// 真伪鉴定(按需):跑能力阶梯探针,结论按模型持久化到条目并打开结果弹窗。
    /// - Parameter model: 指定模型;nil = 第一个未鉴定的模型(全鉴定过取第一个)
    func doVerify(_ id: String, model: String? = nil) {
        guard verifyingModel == nil else { return }
        // 预检也可能等待账本写锁或解析文件来源,与实际探测一样放后台。
        verifyingModel = model ?? ""
        verifyingID = id
        Task { @MainActor in
            defer {
                verifyingModel = nil
                verifyingID = nil
            }
            do {
                let target = try await runOffPool { () throws -> String? in
                    guard let entry = Core.shared.history.find(idPrefix: id), entry.isProbeEnabled else { return nil }
                    let models = entry.models ?? (entry.model.map { [$0] } ?? [])
                    guard let url = entry.url, !url.isEmpty,
                          let key = Core.shared.extractKey(entry), !key.isEmpty, !models.isEmpty else {
                        throw ParseError.io("该条目缺少 URL/key/模型,无法鉴定")
                    }
                    return (model?.trimmingCharacters(in: .whitespacesAndNewlines))
                        .flatMap { m in models.first { $0 == m } }
                        ?? models.first { entry.verifyVerdicts?[$0] == nil }
                        ?? models.first!
                }
                guard let target else { return }
                verifySheetID = id
                verifySheetShown = true
                verifyingModel = target
                let result = try await runOffPool {
                    try Core.shared.probeAuthenticity(entryIDPrefix: id, model: target)
                }
                verifyVerdicts[id] = result.report.verdict
                verifyReports[id] = result.report.lines
            } catch {
                verifyReports[id] = [error.localizedDescription]
                setStatus(error.localizedDescription, ok: false)
            }
            historyVersion += 1
        }
    }

    func setProbeEnabled(_ id: String, enabled: Bool) {
        guard !probeChangingIDs.contains(id) else { return }
        probeChangingIDs.insert(id)
        Task { @MainActor in
            defer { probeChangingIDs.remove(id) }
            do {
                let updated = try await runOffPool {
                    try Core.shared.setProbeEnabled(entryIDPrefix: id, enabled: enabled)
                }
                if editTarget?.id == id { editTarget = updated }
                historyVersion += 1
                let name = updated.name ?? String(updated.id.prefix(8))
                setStatus(enabled
                    ? "已恢复探测：\(name)（Provider 记录仍保留）"
                    : "已停止探测：\(name)（Provider 记录仍保留）", ok: true)
            } catch {
                setStatus("修改探测开关失败: \(error.localizedDescription)", ok: false)
            }
        }
    }

    func setProviderTags(_ id: String, tags: [String]) {
        Task { @MainActor in
            do {
                let updated = try await runOffPool {
                    try Core.shared.setProviderTags(entryIDPrefix: id, tags: tags)
                }
                if editTarget?.id == id { editTarget = updated }
                historyVersion += 1
                setStatus(updated.tags.isEmpty ? "已清除 Provider 标签" : "Provider 标签已更新", ok: true)
            } catch {
                setStatus("修改 Provider 标签失败: \(error.localizedDescription)", ok: false)
            }
        }
    }

    func doRefresh(_ id: String) {
        guard !isBusy else { return }
        refreshingID = id
        isBusy = true
        busyLabel = "重新测试…"
        Task { @MainActor in
            defer {
                refreshingID = nil
                isBusy = false
                busyLabel = ""
            }
            do {
                let msg = try await runOffPool { () throws -> String in
                    try Core.shared.refreshModels(entryIDPrefix: id) { options in
                        self.pickModelsSync(options)
                    }
                }
                setStatus(msg, ok: core.history.presentationSnapshot().first(where: { $0.id == id })?.healthColor.ok == true)
                historyVersion += 1
                notify(summary: "KeyDrop 刷新完成", body: msg)
            } catch {
                let msg = error.localizedDescription
                if msg.contains("已取消") {
                    setStatus("已取消", ok: true)
                } else {
                    setStatus("刷新失败: \(msg)", ok: false)
                }
            }
        }
    }

    func openCPAAPI() {
        cpaAPIKeyInput = Prefs.shared.cpaManagementKey ?? ""
        cpaAPIBaseInput = Prefs.shared.cpaAPIBase ?? ""
        cpaAPIStatus = CPAAPI.apiMode ? "当前:API 模式(不触碰 CPA 数据目录文件)" : "当前:文件直写模式"
        cpaAPIOk = CPAAPI.apiMode
        cpaAPISheetShown = true
    }
    func saveCPAAPI() {
        let key = cpaAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cpaAPIBaseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            cpaAPIStatus = "密钥为空:留空并点「清除」可回到文件模式"; cpaAPIOk = false
            return
        }
        busyLabel = "测试 CPA 管理 API…"
        let prevKey = Prefs.shared.cpaManagementKey
        let prevBase = Prefs.shared.cpaAPIBase
        Task { @MainActor in
            defer { busyLabel = "" }
            let ok: Bool = try await runOffPool { () -> Bool in
                Prefs.shared.cpaManagementKey = key
                Prefs.shared.cpaAPIBase = base.isEmpty ? nil : base
                guard let (_, data) = try? CPAAPI.request("GET", "v0/management/config.yaml") else { return false }
                return data.count > 0
            }
            cpaAPIOk = ok
            if ok {
                // 真实事故(2026-09-22):此前漏调 Prefs.save(),密钥只存在内存,
                // prefs.json 无记录,重启即丢——用户保存成功后查文件发现没有。
                try? Prefs.shared.save()
                // 成功即关窗:设置已持久化,下次打开此面板可再次查看状态
                cpaAPISheetShown = false
            } else {
                // 测试失败不落盘,并回滚内存值,避免半生效状态
                Prefs.shared.cpaManagementKey = prevKey
                Prefs.shared.cpaAPIBase = prevBase
                cpaAPIStatus = "连接失败:检查 CPA 是否运行、密钥是否为管理面板口令"
            }
        }
    }
    func clearCPAAPI() {
        Prefs.shared.cpaManagementKey = nil
        Prefs.shared.cpaAPIBase = nil
        try? Prefs.shared.save()   // 清除同样必须落盘,否则重启后旧密钥“复活”
        cpaAPIKeyInput = ""
        cpaAPIBaseInput = ""
        cpaAPIOk = false
        cpaAPIStatus = "已清除:回到文件直写模式"
    }

    func doActivateCPA(_ id: String) {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "激活 CPA…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                let msg = try await runOffPool { () throws -> String in
                    try Core.shared.activateCPA(entryIDPrefix: id)
                }
                setStatus(msg, ok: true)
                historyVersion += 1
                notify(summary: "CPA 已激活", body: msg)
            } catch {
                setStatus("CPA 激活失败: \(error.localizedDescription)", ok: false)
            }
        }
    }

    func doReimport(_ id: String) {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "重新导入…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                let msg = try await runOffPool { () throws -> String in
                    try Core.shared.reimportToCC(entryIDPrefix: id)
                }
                setStatus(msg, ok: true)
                historyVersion += 1
                notify(summary: "已重新导入", body: msg)
            } catch {
                setStatus("重新导入失败: \(error.localizedDescription)", ok: false)
                historyVersion += 1
            }
        }
    }

    func doSyncTarget(_ id: String, target: String) {
        guard !isBusy else { return }
        let label = ["ccswitch": "cc-switch", "cpa": "CPA", "dsh": "DSH", "grok": "Grok Build", "magpie": "Magpie"][target] ?? target
        isBusy = true
        busyLabel = "同步 \(label)…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                let msg = try await runOffPool {
                    try Core.shared.syncTarget(entryIDPrefix: id, target: target)
                }
                setStatus(msg, ok: true)
                historyVersion += 1
                notify(summary: "\(label) 同步完成", body: msg)
            } catch {
                setStatus("同步 \(label) 失败: \(error.localizedDescription)", ok: false)
                historyVersion += 1
            }
        }
    }

    func showEdit(_ entry: HistoryEntry) {
        editTarget = entry
        editModelsText = (entry.models ?? (entry.model.map { [$0] } ?? [])).joined(separator: ", ")
        editNameText = entry.name ?? ""
        editKeyText = ""
        editNoteText = entry.note ?? ""
        editShown = true
    }

    /// 编辑弹窗「勾选模型」:探测端点真实 /models → 复用导入的勾选弹窗 → 回填文本框。
    /// 多模型条目(20+)用逗号手敲既易漏又易错(真实反馈:midjok.lol 26 模型条目)
    func pickModelsForEdit() {
        guard let entry = editTarget else { return }
        guard !isBusy else { return }
        editShown = false
        isBusy = true
        busyLabel = "探测模型…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
                editShown = true
            }
            do {
                let picked = try await runOffPool { () throws -> [String] in
                    let options = try Core.shared.probeModels(entryIDPrefix: entry.id)
                    guard !options.isEmpty else {
                        throw NSError(domain: "KeyDrop", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "该端点未返回模型列表,请手输模型名"])
                    }
                    return self.pickModelsSync(options)
                }
                if picked.isEmpty {
                    setStatus("已取消勾选,模型未改动", ok: true)
                } else {
                    editModelsText = picked.joined(separator: ", ")
                    setStatus("已勾选 \(picked.count) 个模型,保存后生效", ok: true)
                }
            } catch {
                setStatus("模型探测失败: \(error.localizedDescription)", ok: false)
            }
        }
    }

    func doEdit() {
        guard let entry = editTarget else { return }
        guard !isBusy else { return }
        let models = editModelsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let name = editNameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let newKey = editKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = editNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !models.isEmpty || !name.isEmpty || !newKey.isEmpty || !note.isEmpty else {
            setStatus("至少填写一项(模型/名称/新 key/备注)", ok: false)
            return
        }
        editShown = false
        isBusy = true
        busyLabel = "保存编辑…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                let msg = try await runOffPool { () throws -> String in
                    try Core.shared.editEntry(
                        entryIDPrefix: entry.id,
                        models: models.isEmpty ? nil : models,
                        name: name.isEmpty ? nil : name,
                        key: newKey.isEmpty ? nil : newKey,
                        note: note.isEmpty ? nil : note
                    )
                }
                setStatus(msg, ok: true)
                historyVersion += 1
                notify(summary: "已保存编辑", body: msg)
            } catch {
                setStatus("编辑失败: \(error.localizedDescription)", ok: false)
                historyVersion += 1
            }
        }
    }

    func doLaunchApp(entryID: String, cmd: String) {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "打开应用…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            do {
                // 启动决策必须基于最新记录;在后台读取,避免等待写锁卡住界面。
                let message = try await runOffPool { () throws -> String? in
                    let entry = Core.shared.history.find(idPrefix: entryID)
                    let needsActivate = entry?.targets.contains("cpa") == true
                        && entry?.targets.contains(where: { $0.hasPrefix("ccswitch") }) != true
                        && entry?.targets.contains("grok") != true
                    return needsActivate ? try Core.shared.activateCPA(entryIDPrefix: entryID) : nil
                }
                if let message {
                    setStatus(message, ok: true)
                    historyVersion += 1
                }
                Self.openTerminal(cmd)
            } catch {
                setStatus("CPA 激活失败: \(error.localizedDescription)", ok: false)
            }
        }
    }

    static func openTerminal(_ cmd: String) {
        // 白名单校验:命令经 osascript 拼接写入终端 shell,一旦未来把用户数据
        // (条目名/URL 等)拼进 cmd 就是注入漏洞。此处只允许三种启动目标。
        guard ["opencode", "codex", "claude", "grok"].contains(cmd) else {
            AppLog.error("openTerminal 拒绝非白名单命令: \(cmd)")
            return
        }
        let escaped = cmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        DispatchQueue.global(qos: .userInitiated).async {
            let iTermScript = """
            tell application "System Events"
                if (name of processes) contains "iTerm2" or (name of processes) contains "iTerm" then
                    tell application "iTerm"
                        activate
                        if (count of windows) = 0 then
                            create window with default profile
                        end if
                        tell current window
                            create tab with default profile
                            tell current session
                                write text "\(escaped)"
                            end tell
                        end tell
                    end tell
                    return "ok"
                end if
            end tell
            return "fallback"
            """
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", iTermScript]
            let pipe = Pipe()
            proc.standardOutput = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if out == "ok" { return }
            } catch {}

            let termScript = """
            tell application "Terminal"
                activate
                do script "\(escaped)"
            end tell
            """
            let fallback = Process()
            fallback.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            fallback.arguments = ["-e", termScript]
            try? fallback.run()
        }
    }

    /// 节流 + 互斥:面板每次重新显示 onAppear 都会调这里,
    // 若不节流,用户每切一次面板就对全部 key 发一轮真实测试请求(白烧额度);
    // 若不互斥,多份扫描并发执行会互相覆盖 status、反复刷新整表
    private var lastHealthScanAt: Date?
    private var healthScanRunning = false
    /// 上次提醒过的未绑定账号数:数量不变就不重复记日志,变了(新增/绑完)才再提醒
    static var lastLoggedUnboundCount: Int = -1
    /// WebDAV 自动同步 tick(每 30 分钟 + 启动后 15 秒):
    /// 自动拉取(订阅端)= 远端快照更新时按 feed 语义合并 + 产物重放;
    /// 自动推送(维护端)= 账本内容指纹变化时覆盖远端快照。
    /// 设置面板打开或正在同步时不跑(用户正在编辑字段);网络失败只落日志。
    func webdavAutoSyncTick() {
        guard !settingsShown, !isBusy, !syncing else { return }
        let p = Prefs.shared
        guard let url = p.webdavURL, !url.isEmpty, let user = p.webdavUser, !user.isEmpty,
              let pass = p.webdavPass, !pass.isEmpty, let ep = p.webdavExportPass, !ep.isEmpty else { return }
        let autoPull = p.webdavAutoPull
        let autoPush = p.webdavAutoPush
        guard autoPull || autoPush else { return }
        syncing = true
        Task { @MainActor [weak self] in
            defer {
                self?.syncing = false
                self?.historyVersion += 1
            }
            try await runOffPool(qos: .utility) { [weak self] in
                do {
                    if autoPull {
                        let msg = try Core.shared.webdavPull(replay: true, onlyIfNewer: true)
                        if !msg.contains("无更新") {
                            AppLog.info("WebDAV 自动拉取: \(msg)")
                            self?.notify(summary: "WebDAV 已同步", body: msg)
                        }
                    }
                    if autoPush {
                        let msg = try Core.shared.webdavPush(force: false)
                        if !msg.contains("无变更") { AppLog.info("WebDAV 自动推送: \(msg)") }
                    }
                } catch {
                    AppLog.error("WebDAV 自动同步失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func scanHealth() {
        if let last = lastHealthScanAt, Date().timeIntervalSince(last) < 600 { return }
        guard !healthScanRunning else { return }
        healthScanRunning = true
        lastHealthScanAt = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // OAuth 账号代理绑定提醒:只数数 + 落日志,绝不自动改 auth 文件
            // (批量写另一个应用的凭证必须显式触发;粘性设计保证手动重跑永远安全)。
            // 放在 UI 层巡检而非 Core.scanHealth:测试套件跑得到 Core,碰不到 AppState,
            // 免得测试环境经 docker inspect 触到开发者真实 auth-dir。
            // API 模式扫描走 /auth-files 管理端点;defaultAuthDir 的 locateConfig/fileExists
            // 会 stat Documents 下的 auth-dir —— TCC「文稿」弹窗来源(2026-09-25:
            // v1.4.32 上每次巡检即弹),apiMode 下绝不触碰
            let unbound = ProxyPool.unboundAccounts(
                authDir: CPAAPI.apiMode ? nil : ProxyPool.defaultAuthDir()
            ).count
            if unbound > 0 && unbound != Self.lastLoggedUnboundCount {
                Self.lastLoggedUnboundCount = unbound
                AppLog.info("CPA: \(unbound) 个 OAuth 账号未绑定独立代理,运行 KeyDrop proxy-pool 一键粘性绑定(默认读 ~/.keydrop/proxy-pool.txt)")
            }
            Core.shared.scanHealth { msgs in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.healthScanRunning = false
                    self.historyVersion += 1
                    if !msgs.isEmpty {
                        // 扫描消息不再弹 statusText 横幅(用户确认:每 10 分钟弹一次纯打扰,
                        // 条目级变化由圆点/行内状态和监控格条承载)—— 落日志即可
                        AppLog.info("健康扫描: " + msgs.joined(separator: "; "))
                    }
                }
            }
        }
    }

    func startHealthTimer() {
        guard healthTimer == nil else { return }
        healthTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.scanHealth()
        }
    }

    func clearFailed(ids displayedIDs: [String]) {
        let selected = Set(displayedIDs)
        let ids = core.history.presentationSnapshot()
            .filter { selected.contains($0.id) && ($0.availability == .dead || $0.availability == .error) }
            .map { $0.id }
        guard !ids.isEmpty, !isBusy else { return }
        isBusy = true
        busyLabel = "删除所选记录 \(ids.count) 条…"
        Task { @MainActor in
            defer {
                isBusy = false
                busyLabel = ""
            }
            var failed: [String] = []
            var deleted = 0
            for id in ids {
                do {
                    let msg = try await runOffPool {
                        guard let current = Core.shared.history.find(idPrefix: id),
                              current.availability == .dead || current.availability == .error else { return "" }
                        return try Core.shared.delete(entryIDPrefix: id)
                    }
                    if !msg.isEmpty {
                        deleted += 1
                        AppLog.info("删除所选失败记录: \(msg)")
                    }
                } catch {
                    failed.append("\(id.prefix(8)) \(error.localizedDescription)")
                }
            }
            historyVersion += 1
            if failed.isEmpty {
                setStatus("已删除 \(deleted) 条记录", ok: true)
            } else {
                setStatus("清除完成,\(failed.count) 条失败: \(failed.prefix(3).joined(separator: "; "))", ok: false)
            }
        }
    }

    func setStatus(_ s: String, ok: Bool) {
        if ok { AppLog.info(s) } else { AppLog.error(s) }
        statusText = s
        statusOK = ok
        statusClearTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.statusText = ""
        }
        statusClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: task)
    }

    func toggleUseCC() {
        useCC.toggle()
        prefs.useCC = useCC
        try? prefs.save()
    }

    func toggleUseGrok() {
        useGrok.toggle()
        prefs.useGrok = useGrok
        try? prefs.save()
    }

    func toggleUseCPA() {
        useCPA.toggle()
        prefs.useCPA = useCPA
        try? prefs.save()
    }

    func toggleUseDSH() {
        useDSH.toggle()
        prefs.useDSH = useDSH
        try? prefs.save()
    }

    func toggleUseMagpie() {
        useMagpie.toggle()
        prefs.useMagpie = useMagpie
        do { try prefs.save() }
        catch { setStatus("Magpie 偏好保存失败: \(error.localizedDescription)", ok: false) }
    }

    func setProxy(_ v: String) {
        // 输入过程只更新显示文本;持久化的是规范化值,保证半截输入不落盘
        proxyText = v
        prefs.proxy = Core.normalizeProxyInput(v)
        try? prefs.save()
    }

    /// 提交(回车/失焦)时把显示也规范化成完整 URL,所见即所存
    func commitProxy() {
        let normalized = Core.normalizeProxyInput(proxyText)
        proxyText = normalized
        prefs.proxy = normalized
        try? prefs.save()
    }

    /// 顶栏「代理」下拉的候选:逐个 TCP 探测候选端口。
    /// 最坏 6×300ms,必须后台跑,否则面板出现时会卡住主线程
    func refreshProxyCandidates() {
        guard !proxyProbing else { return }
        proxyProbing = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Core.localProxyCandidates()
            DispatchQueue.main.async {
                self?.proxyCandidates = found
                self?.proxyProbing = false
            }
        }
    }

    /// 选中一个代理:走 setProxy 同一条路,保证规范化 + 落盘一致
    func pickProxy(_ candidate: Core.ProxyCandidate) {
        setProxy(candidate.url)
    }

    private var prefs: Prefs { Prefs.shared }

    func notify(summary: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = summary
            content.body = String(body.prefix(800))
            let req = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            center.add(req)
        }
    }
}

// MARK: - History row

/// 一个监控点同时记录上游和可选 CPA 链路；任一路径明确失败都不能算通过。
enum MonitorPresentation {
    static let refreshActionLabel = "可用性重测"

    static func cpaBadgeLabel(_ entry: HistoryEntry) -> String? {
        guard entry.isProbeEnabled, entry.cpaStatusLabel != nil else { return nil }
        return entry.currentCPAResult.map { $0 ? "CPA ✓" : "CPA ⚠" } ?? "CPA 待验证"
    }

    static func cpaBadgeHelp(_ entry: HistoryEntry) -> String {
        [entry.cpaStatusLabel, entry.displayHealthDetail,
         "点击「可用性重测」重新验证上游和适用的 CPA 链路"].compactMap { $0 }.joined(separator: "\n")
    }

    static func passed(_ point: ProbePoint) -> Bool { point.ok && point.cpa != false }

    static func uptimePercent(_ log: [ProbePoint]) -> Int? {
        guard !log.isEmpty else { return nil }
        let count = log.filter(passed).count
        return Int((Double(count) / Double(log.count) * 100).rounded())
    }
}

private struct ProviderTagsEditor: View {
    let tags: [String]
    let onUpdate: ([String]) -> Void
    @State private var draft = ""

    private func addTag() {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        onUpdate(HistoryEntry.normalizedTags(tags + [value]))
        draft = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Provider 标签", systemImage: "tag")
                    .font(.headline)
                Spacer()
                Text("仅本地标记")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if tags.isEmpty {
                Text("还没有标签。可标记为“疑似数据窃取”、 “暂不信任”等。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), alignment: .leading)],
                          alignment: .leading, spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        HStack(spacing: 4) {
                            Text(tag)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                onUpdate(tags.filter { $0 != tag })
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("删除标签 \(tag)")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.accentColor.opacity(0.12))
                                .overlay(Capsule().stroke(Color.accentColor.opacity(0.24), lineWidth: 0.7))
                        )
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("输入标签后回车", text: $draft)
                    .accessibilityIdentifier("provider-tags-input")
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addTag)
                Button("添加", action: addTag)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("标签只用于你的本地 Provider 管理，不会改变探测结果或自动判定。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 300)
    }
}

struct HistoryRow: View {
    /// 单模型监控格条:该模型的采集轨迹;未采集显示浅灰待采格。
    /// 两种状态都用固定格宽 → 总宽恒定,不随模型名长短/记录数变化(用户反馈:有的宽有的窄)
    @ViewBuilder
    private func modelSparkline(_ m: String) -> some View {
        let log = entry.isDSHOnly ? [] : entry.modelProbeLog?[m] ?? []
        if log.isEmpty {
            MonitorSparkline(log: log, slots: 14, height: 14, cellWidth: 6, context: "\(providerContext) · \(m)")
                .help("\(providerContext) · \(m) · 尚无探测记录")
        } else {
            let up = MonitorPresentation.uptimePercent(log) ?? 0
            MonitorSparkline(log: log, slots: 14, height: 14, cellWidth: 6, context: "\(providerContext) · \(m)")
                .help("\(providerContext) · \(m) · 绿=通过 <3s，橙=通过 3–8s，紫=通过 ≥8s，蓝=通过但无耗时，红=上游或 CPA 链路失败")
            Text("\(up)%")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(up >= 95
                    ? Color(red: 0.22, green: 0.58, blue: 0.40)
                    : (up >= 80 ? Color.orange : Color.red))
                .frame(width: 34, alignment: .trailing)
                .help("\(providerContext) · \(m) · 已采样探测通过率 \(up)%（CPA 链路失败计为失败）")
        }
    }

    private var providerContext: String {
        "\(entry.name ?? "Provider") · \(entry.id.prefix(8))"
    }

    /// 实战监控徽章:探测延迟 / CPA 链路状态 / 最近验证时间。
    /// 拆成独立方法:内联在主行时表达式过复杂,SwiftUI 类型检查超时
    @ViewBuilder
    private func monitorBadges(_ entry: HistoryEntry) -> some View {
        if let ms = entry.latencyMs, ms.isFinite, ms >= 0, entry.healthColor.ok {
            Text("·")
            Text(String(format: "%.1fs", ms / 1000))
                .foregroundStyle(ms > 8000
                    ? Color(red: 0.85, green: 0.55, blue: 0.15)
                    : Color.secondary.opacity(0.9))
                .help("\(providerContext) · 最近一次通过的探测耗时 \(String(format: "%.0f", ms)) ms")
        }
        if let label = MonitorPresentation.cpaBadgeLabel(entry) {
            Text("·")
            Text(label)
                .foregroundStyle(entry.currentCPAResult == true
                    ? Color(red: 0.22, green: 0.58, blue: 0.40)
                    : Color.secondary)
                .help("\(providerContext) · " + MonitorPresentation.cpaBadgeHelp(entry))
        }
        if let at = entry.healthAt {
            Text("·")
            Text(Self.healthAgeStr(at))
                .help("\(providerContext) · 最近一次探测时间")
        }
    }

    /// 健康验证距今的人类可读时长(监控:让"可用"带着新鲜度)
    static func healthAgeStr(_ at: TimeInterval) -> String {
        let mins = Int((Date().timeIntervalSince1970 - at) / 60)
        if mins < 1 { return "刚刚探测" }
        if mins < 60 { return "\(mins) 分钟前探测" }
        let hrs = mins / 60
        if hrs < 24 { return "\(hrs) 小时前探测" }
        return "\(hrs / 24) 天前探测"
    }

    let entry: HistoryEntry
    let refreshing: Bool
    let busy: Bool
    let onDelete: () -> Void
    let onVerify: (String) -> Void
    var verifyRunning: Bool = false
    var verifyVerdict: String? = nil
    let onCopy: (String) -> Void
    let onCopyId: (String) -> Void
    let onRefresh: (String) -> Void
    let onSyncTarget: (String, String) -> Void
    let onLaunchApp: (String, String) -> Void
    let onCopyCurl: () -> Void
    let onReimport: () -> Void
    let onEdit: () -> Void
    let highlighted: Bool
    var onSetProbeEnabled: (String, Bool) -> Void = { _, _ in }
    var probeChanging: Bool = false
    var onSetTags: (String, [String]) -> Void = { _, _ in }
    @State private var showDeleteConfirm = false
    @State private var showTagsEditor = false
    @State private var hovered = false

    private var appLaunch: (cmd: String, icon: String, color: Color)? {
        if entry.targets.contains("grok") { return ("grok", "sparkles", Color(red: 0.35, green: 0.45, blue: 0.85)) }
        if entry.targets.contains("ccswitch-opencode") { return ("opencode", "chevron.left.forwardslash.chevron.right", Color(red: 0.25, green: 0.48, blue: 0.85)) }
        if entry.targets.contains("ccswitch-codex") { return ("codex", "c.circle.fill", Color(red: 0.22, green: 0.62, blue: 0.40)) }
        if entry.targets.contains("ccswitch") { return ("claude", "star.fill", Color(red: 0.85, green: 0.48, blue: 0.18)) }
        if entry.targets.contains("cpa") {
            let models = entry.models ?? (entry.model.map { [$0] } ?? [])
            // 空模型列表(未探测/探测失败的多 key 条目)不得默认 claude:
            // CPA 聚合的中转 key 大多是通用 chat 模型,误标 claude 会把
            // 「打开应用」激活到 Claude Code(真实事故:nvapi 批量导入被显示为 claude)
            let appType = Core.routeAppType(selectedModels: models, modelsOverride: nil, default: "opencode")
            switch appType {
            case "claude": return ("claude", "star.fill", Color(red: 0.85, green: 0.48, blue: 0.18))
            case "codex": return ("codex", "c.circle.fill", Color(red: 0.22, green: 0.62, blue: 0.40))
            default: return ("opencode", "chevron.left.forwardslash.chevron.right", Color(red: 0.25, green: 0.48, blue: 0.85))
            }
        }
        return nil
    }

    var body: some View {
        let launch = appLaunch
        let displayModels = entry.configuredModels
        // 多 key 条目账本不落 key 字段(只记「N 个 key」),凭据能从 raw 恢复,
        // 所以按钮可见性也必须走 extractKey —— 否则 v1.4.51 修好的重测/curl 在这类行上根本点不到
        let testable = !entry.isDSHOnly && entry.status == "active" && entry.url != nil
            && Core.shared.extractKey(entry) != nil
        let availability = entry.availability
        let dotColor: Color = {
            switch availability {
            case .available, .proxyAvailable: return Color(red: 0.28, green: 0.68, blue: 0.42)
            case .partial, .retry, .quota, .chainError, .syncError, .poolPartial: return Color(red: 0.93, green: 0.68, blue: 0.20)
            case .error, .dead: return Color(red: 0.86, green: 0.28, blue: 0.24)
            case .probeDisabled, .dshOnly, .unverified, .reachable, .chainUnverified, .inactive: return Color.secondary.opacity(0.65)
            }
        }()
        let detail = entry.displayHealthDetail.map { "\n" + String($0.prefix(240)) } ?? ""
        let dotTip = "\(providerContext)\n\(availability.label)\(detail)"

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.id, forType: .string)
                    onCopyId(entry.id)
                } label: {
                    Text(entry.id.prefix(8))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("点击复制完整 ID")
                .frame(minWidth: 54, alignment: .leading)

                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .padding(.top, 4)
                    .help(dotTip)

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.summary)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if availability != .inactive {
                        Text(availability.label)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(dotTip)
                    }
                    HStack(spacing: 6) {
                        Text(entry.timeStr)
                        Text("·")
                        Text(entry.format)
                        Text("·")
                        Text(entry.keyMasked)
                        if entry.targets.contains("dsh") {
                            Text("DSH")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(red: 0.85, green: 0.55, blue: 0.15))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color(red: 0.85, green: 0.55, blue: 0.15).opacity(0.13))
                                )
                                .help("\(providerContext) · 已同步到 DeepSeek Harness")
                        }
                        if entry.currentCPAResult == false {
                            // 经 CPA 网关的真实链路探测失败:上游直连是通的,
                            // 但用户真实流量走的链路断了——行内可见而非只藏在 tooltip
                            Text("CPA 链路 ✗")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(red: 0.86, green: 0.28, blue: 0.24))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color(red: 0.86, green: 0.28, blue: 0.24).opacity(0.13))
                                )
                                .help("\(providerContext) · 最近一次 CPA 链路探测失败")
                        }
                        ForEach(Array(entry.tags.prefix(3)), id: \.self) { tag in
                            Text(tag)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.11)))
                                .help("Provider 标签：\(tag)")
                        }
                        if entry.tags.count > 3 {
                            Text("+\(entry.tags.count - 3)")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .help("还有 \(entry.tags.count - 3) 个 Provider 标签")
                        }
                        Button {
                            showTagsEditor = true
                        } label: {
                            Image(systemName: entry.tags.isEmpty ? "tag" : "tag.fill")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(entry.tags.isEmpty ? Color.secondary : Color.accentColor)
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .help(entry.tags.isEmpty ? "添加 Provider 标签" : "管理 Provider 标签")
                        .accessibilityLabel(entry.tags.isEmpty ? "添加 Provider 标签" : "管理 Provider 标签")
                        .accessibilityIdentifier("provider-tags-button")
                        .popover(isPresented: $showTagsEditor, arrowEdge: .trailing) {
                            ProviderTagsEditor(tags: entry.tags) { tags in
                                onSetTags(entry.id, tags)
                            }
                        }
                        monitorBadges(entry)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                    if !entry.isProbeEnabled {
                        Text("已禁用所有探测 · 下方采样为历史结果")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    if let credentials = entry.credentialStatusLabel {
                        Text(credentials).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    if let modelListStatus = entry.modelListStatusLabel {
                        Text(modelListStatus).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    if !displayModels.isEmpty {
                        Text(entry.upstreamModelStatusLabel)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        // 每个模型一行:模型名(点击复制)+ 右侧该模型的监控格条
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(displayModels, id: \.self) { m in
                                HStack(spacing: 8) {
                                    Button {
                                        onCopy(m)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "doc.on.doc")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                            Text(CCSwitchWriter.copyModelName(for: entry, model: m))
                                                .font(.system(size: 11, design: .monospaced))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(Color(red: 0.22, green: 0.58, blue: 0.40))
                                    .help("点击复制，去 \(launch?.cmd ?? "AI 客户端") /model 粘贴即可唯一定位")
                                    Spacer(minLength: 4)
                                    modelSparkline(m)
                                }
                            }
                        }
                        .padding(.top, 1)
                    }
                    // key 级格条不再上行:当前死活由圆点和行内状态表达,时间轴历史(何时死/挂几次/
                    // 延迟趋势)在「监控」弹窗的趋势图与事件记录里完整保留。监控系统本身
                    // (scanHealth)不受影响，仍会按实际状态更新记录，
                    // 也是充值后自动复活的检测器
                }

                Spacer(minLength: 4)

                if entry.status == "active" {
                    HStack(spacing: 10) {
                        if entry.url != nil && !entry.isDSHOnly {
                            Button { onSetProbeEnabled(entry.id, !entry.isProbeEnabled) } label: {
                                if probeChanging {
                                    ProgressView()
                                        .controlSize(.small)
                                        .frame(width: 14, height: 14)
                                } else {
                                    Image(systemName: entry.isProbeEnabled ? "pause.circle" : "eye.slash")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(probeChanging)
                            .accessibilityLabel(probeChanging
                                ? "正在修改探测状态"
                                : (entry.isProbeEnabled ? "停止此 provider 探测" : "恢复此 provider 探测"))
                            .help(probeChanging
                                ? "正在保存探测状态，Provider 记录不会删除"
                                : (entry.isProbeEnabled
                                    ? "停止此 provider 的自动探测；Provider 记录仍保留"
                                    : "恢复此 provider 的探测；不会删除历史记录"))
                        }
                        if testable {
                            Button {
                                onVerify(entry.id)
                            } label: {
                                if verifyRunning {
                                    ProgressView()
                                        .controlSize(.small)
                                        .frame(width: 14, height: 14)
                                } else {
                                    Image(systemName: "checkmark.seal")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(entry.isProbeEnabled
                                            ? (VerifyPresentation.color(verifyVerdict) ?? Color(red: 0.45, green: 0.45, blue: 0.52))
                                            : Color.secondary.opacity(0.45))
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(verifyRunning || busy || !entry.isProbeEnabled)
                            .accessibilityLabel(VerifyPresentation.actionLabel)
                            .help(VerifyPresentation.tooltip(entry: entry, latest: verifyVerdict))

                            Menu {
                                Button("复制 BaseURL") {
                                    onCopy(entry.url ?? "")
                                }
                                .disabled(entry.url == nil)
                                Button("复制 API Key") {
                                    onCopy(Core.shared.extractKey(entry) ?? "")
                                }
                                .disabled(!testable)
                                if !displayModels.isEmpty {
                                    Menu("复制模型名") {
                                        ForEach(displayModels, id: \.self) { m in
                                            let name = CCSwitchWriter.copyModelName(for: entry, model: m)
                                            Button(name) { onCopy(name) }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 2) {
                                    Image(systemName: "terminal")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(Color(red: 0.35, green: 0.40, blue: 0.48))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 7, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                            } primaryAction: {
                                // 主操作 = 原行为:点击即复制 curl;下拉才是细分复制
                                onCopyCurl()
                            }
                            .disabled(busy)
                            .help("点击复制可运行的 curl;长按按钮可选复制 BaseURL / API Key / 模型名")

                            Button {
                                onRefresh(entry.id)
                            } label: {
                                if refreshing {
                                    ProgressView()
                                        .controlSize(.small)
                                        .frame(width: 14, height: 14)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(entry.isProbeEnabled ? Color(red: 0.28, green: 0.48, blue: 0.82) : Color.secondary.opacity(0.45))
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(refreshing || busy || !entry.isProbeEnabled)
                            .accessibilityLabel(MonitorPresentation.refreshActionLabel)
                            .help(!entry.isProbeEnabled ? "此 provider 已禁用探测，请先开启「允许探测」" : (refreshing ? "测试中…" : "可用性重测：验证上游和适用的 CPA 链路，并更新模型列表"))

                            Menu {
                                Section("同步到…") {
                                    Button { onSyncTarget(entry.id, "ccswitch") } label: {
                                        Label("cc-switch(编码 Agent)", systemImage: "star.fill")
                                    }
                                    Button { onSyncTarget(entry.id, "cpa") } label: {
                                        Label("CPA(本地聚合池)", systemImage: "shippingbox.fill")
                                    }
                                    Button { onSyncTarget(entry.id, "dsh") } label: {
                                        Label(entry.targets.contains("dsh") ? "DSH(重新同步)" : "DSH(DeepSeek Harness)",
                                              systemImage: "arrow.down.circle")
                                    }
                                    Button { onSyncTarget(entry.id, "grok") } label: {
                                        Label("Grok Build", systemImage: "sparkles")
                                    }
                                    Button { onSyncTarget(entry.id, "magpie") } label: {
                                        Label(entry.targets.contains("magpie") ? "Magpie(重新同步)" : "Magpie",
                                              systemImage: "server.rack")
                                    }
                                }
                            } label: {
                                Image(systemName: entry.targets.contains("dsh")
                                      ? "checkmark.circle.fill" : "arrow.down.circle")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color(red: 0.85, green: 0.55, blue: 0.15))
                            }
                            .menuStyle(.borderlessButton)
                            .disabled(busy)
                            .help("选择同步目标")
                        }
                        if entry.isDSHOnly {
                            Button { onSyncTarget(entry.id, "dsh") } label: {
                                Image(systemName: "arrow.down.circle")
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                            .help("\(providerContext) · 重新同步 DSH")
                        }
                        if let app = launch {
                            Button {
                                onLaunchApp(entry.id, app.cmd)
                            } label: {
                                Image(systemName: app.icon)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(app.color)
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                            .help(
                                entry.targets.contains("cpa") && !entry.targets.contains(where: { $0.hasPrefix("ccswitch") })
                                ? "写入 cc-switch 并打开 \(app.cmd)"
                                : "打开 \(app.cmd)"
                            )
                        }
                        Button {
                            onEdit()
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(red: 0.55, green: 0.55, blue: 0.62))
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .help("编辑模型 / 名称")
                        Button {
                            showDeleteConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(red: 0.78, green: 0.28, blue: 0.24).opacity(0.85))
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                        .help("删除")
                        .confirmationDialog(
                            "确认删除?",
                            isPresented: $showDeleteConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("删除", role: .destructive) { onDelete() }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("将删除: \(entry.summary)\n此操作会从已同步的目标（含 Magpie）移除该配置。")
                        }
                        if entry.ccMissing == true {
                            Button {
                                onReimport()
                            } label: {
                                Image(systemName: "arrow.uturn.backward.circle")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color(red: 0.85, green: 0.55, blue: 0.15))
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                            .help("重新导入 cc-switch(provider 缺失但 key 可用)")
                        }
                    }
                } else {
                    Text("已删")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        // 行 hover:URL/模型/key 掩码/健康详情/延迟/uptime/CPA 链路/鉴定/写入目标
        // (行本身保持紧凑,信息全放悬浮层)
        .help(entry.richTooltip)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(highlighted
                      ? Color.accentColor.opacity(0.10)
                      : (hovered ? Color.primary.opacity(0.04) : Color.clear))
                .overlay(
                    highlighted
                        ? RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1)
                        : nil
                )
        )
        .animation(.easeOut(duration: 0.2), value: highlighted)
        .onHover { hovered = $0 }
        .contentShape(Rectangle())
    }
}

// MARK: - Model picker

struct ModelPickerView: View {
    @ObservedObject var state: AppState
    @State private var query = ""
    @State private var selected: Set<String> = []
    @State private var allOptions: [String] = []
    @State private var customInput = ""

    var filtered: [String] {
        ModelSearch.filter(allOptions, query: query)
    }

    private var customModels: [String] {
        customInput
            .split { $0 == "," || $0 == "，" || $0 == "\n" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(allOptions.isEmpty
                 ? "未检测到模型列表，手动输入模型名"
                 : "选择要导入的模型")
                .font(.system(size: 14, weight: .semibold))
            Text(allOptions.isEmpty
                 ? "多个模型用逗号或换行分隔"
                 : "可多选；导入后去 opencode /model 切换")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if allOptions.isEmpty {
                TextField("例如: doubao-1-5-pro-32k-250115", text: $customInput, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(3...6)
            } else {
                TextField("过滤模型…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered, id: \.self) { m in
                            Toggle(isOn: Binding(
                                get: { selected.contains(m) },
                                set: { on in
                                    if on { selected.insert(m) } else { selected.remove(m) }
                                }
                            )) {
                                Text(m)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .toggleStyle(.checkbox)
                            .padding(.vertical, 3)
                            Divider().opacity(0.25)
                        }
                    }
                }
                .frame(minHeight: 180, maxHeight: 300)
            }

            HStack(spacing: 8) {
                if !allOptions.isEmpty {
                    Button("全选") { selected = Set(filtered) }
                    Button("清空") { selected = [] }
                    Text("已选 \(selected.count) / \(allOptions.count)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                } else {
                    Text("已输入 \(customModels.count) 个模型")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { state.cancelModelPicker() }
                    .keyboardShortcut(.escape, modifiers: [])
                if allOptions.isEmpty {
                    Button(customModels.isEmpty ? "请输入模型" : "导入 \(customModels.count) 个") {
                        state.confirmModelPicker(customModels)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(customModels.isEmpty)
                    .keyboardShortcut(.return, modifiers: [])
                } else {
                    Button(selected.isEmpty ? "请勾选模型" : "导入 \(selected.count) 个") {
                        // Set 无序:按 allOptions(探测优先级)顺序传出,
                        // 保证 entry.model=第一个勾选是确定的,不随哈希顺序漂移
                        state.confirmModelPicker(allOptions.filter { selected.contains($0) })
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty)
                    .keyboardShortcut(.return, modifiers: [])
                }
            }
        }
        .padding(18)
        .frame(width: 540)
        .onAppear {
            allOptions = state.modelPickerOptions
            selected = state.modelPickerPreselected
        }
    }
}

// MARK: - Clash preview

struct ClashPreviewView: View {
    @ObservedObject var state: AppState

    private var validCount: Int {
        state.clashPreviewProxies.filter { AppState.clashNodeValid($0) }.count
    }

    private var validIndexes: [Int] {
        Array(state.clashPreviewProxies.enumerated()
            .filter { AppState.clashNodeValid($0.element) }
            .map(\.offset))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("检测到 \(state.clashPreviewProxies.count) 个代理节点")
                .font(.system(size: 14, weight: .semibold))
            Text("勾选要写入的节点(默认全选);没勾的不会进 Clash 配置")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(state.clashPreviewProxies.enumerated()), id: \.offset) { idx, p in
                        let valid = AppState.clashNodeValid(p)
                        Toggle(isOn: Binding(
                            get: { state.clashSelected.contains(idx) },
                            set: { on in
                                if on { state.clashSelected.insert(idx) } else { state.clashSelected.remove(idx) }
                            }
                        )) {
                            HStack(spacing: 8) {
                                Text(p.type.uppercased())
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08)))
                                Text(p.name)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(valid ? "\(p.server):\(p.port)" : "无效节点")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(valid ? .secondary : Color(red: 0.8, green: 0.3, blue: 0.25))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(!valid)
                        .padding(.vertical, 3)
                        Divider().opacity(0.25)
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 300)

            HStack(spacing: 8) {
                Button("全选") { state.clashSelected = Set(validIndexes) }
                Button("清空") { state.clashSelected = [] }
                Text("已选 \(state.clashSelected.count) / \(validCount)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                if validCount < state.clashPreviewProxies.count {
                    Text("另有 \(state.clashPreviewProxies.count - validCount) 个无效节点")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(red: 0.85, green: 0.45, blue: 0.15))
                }
                Spacer()
                Button("取消") {
                    state.clashPreviewShown = false
                    state.clashPreviewProxies = []
                    state.clashSelected = []
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(state.clashSelected.isEmpty ? "请勾选节点" : "导入 \(state.clashSelected.count) 个") {
                    state.doAddClashProxies()
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.clashSelected.isEmpty || state.isBusy)
                .keyboardShortcut(.return, modifiers: [])
            }
        }
        .padding(18)
        .frame(width: 520)
    }
}

// MARK: - 帮助

struct HelpView: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("KeyDrop 使用说明")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text("v\(Version.currentVersion())")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    section("贴 key 即用", icon: "arrow.down.doc") {
                        item("粘贴内容后点「导入」,自动解析 URL / key / 模型,测试通过后写入开启的通道(cc-switch / CPA 等)")
                        item("支持任意格式:明文 key、API 链接、curl 命令(含 \\ 续行)、订阅地址")
                        item("自动去噪:多余空格、空行、重复 key、平台前缀文案自动清理")
                    }
                    section("双通道写入", icon: "arrow.left.arrow.right") {
                        item("cc-switch:创建 provider 并激活;直写 Claude Code 配置,重开会话生效")
                        item("CPA:写入 Cliproxy API 的 config.yaml,运行时会自动热重载")
                        item("顶栏 cc-switch / Magpie / Grok / CPA / DSH 开关控制首次导入目标，可同时开启")
                        item("Magpie 自动识别本机安装；远程连接可点 Magpie 旁的齿轮设置 Web 管理链接")
                        item("已有条目可点击行内向下箭头，将同一 URL / key / 模型同步到 Magpie 等目标；重复点击会更新")
                    }
                    section("代理", icon: "network") {
                        item("顶栏「代理」框填本地代理,如 http://127.0.0.1:7890;右侧 ▾ 列出本机在听的代理端口,点一下即填入")
                        item("写入时同步到 Claude Code 环境变量与 CPA 条目级 proxy-url;留空则清除旧代理")
                        item("Codex 特殊:其配置不支持代理字段。被墙网关导入 codex 后,请在 cc-switch「代理」面板开启 Codex 接管,或启动 codex 前 export HTTPS_PROXY")
                    }
                    section("健康探测与清理", icon: "heart") {
                        item("每条 provider 可独立禁用探测；站方禁止探测时请在导入前取消「允许探测」，或用行内暂停按钮。关闭后不会获取模型列表或进行真伪鉴定")
                        item("Provider 默认按最近导入排序；导入完成后自动清空旧筛选并定位记录，搜索框旁可按状态筛选")
                        item("每小时自动探测。所选模型及适用的 CPA 链路通过后才标记为「已验证可用」；具体状态显示在每条记录内")
                        item("行内 ↻ 是可用性重测；认证章是真伪鉴定，只评估模型能力。上游与 CPA 分别计数，待验证表示尚缺少完整实测证据")
                        item("监控格从左到右记录历史，右侧最新。历史红格保留，当前状态按最新实测判断")
                        item("失败记录可先刷新重试；批量删除仅处理当前筛选出的失败记录，并需确认")
                        item("单条删除:历史行垃圾桶图标;删除时自动还原被暂存的旧 provider")
                    }
                    section("模型", icon: "brain") {
                        item("粘贴内容含多个模型时,弹窗勾选要导入的模型")
                        item("历史行可复制模型名、复制 curl、重测健康、直接启动对应应用")
                    }
                    section("Clash 订阅", icon: "bolt") {
                        item("粘贴 Clash 订阅链接或节点列表,自动写入 Clash Party profiles 目录")
                    }
                    section("其他", icon: "info.circle") {
                        item("快捷键:⌘⏎ 快速导入")
                        item("状态栏显示导入/测试结果;失败时日志在 ~/Library/Logs/KeyDrop/keydrop.log")
                        item("命令行:KeyDrop --help 查看 CLI 用法(适合脚本/批量导入)")
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 440, height: 480)
    }

    private func section(_ title: String, icon: String, @ViewBuilder body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.primary)
            body()
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
    }

    private func item(_ text: String) -> some View {
        Text("· \(text)")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Edit sheet

struct EditView: View {
    @ObservedObject var state: AppState
    @State private var probeRunning = false
    @State private var probeVerdict: String?
    @State private var probeReport: [String] = []

    /// 真伪鉴定:对当前条目(或新填的 key)跑能力阶梯探针
    private func probeAuthenticity() {
        guard let entry = state.editTarget, let url = entry.url, !url.isEmpty else { return }
        let key = state.editKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = key.isEmpty ? (entry.key ?? "") : key
        guard !effectiveKey.isEmpty else { return }
        let models = state.editModelsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let model = models.first else { return }
        probeRunning = true
        probeVerdict = nil
        probeReport = []
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try Core.shared.previewAuthenticity(entryIDPrefix: entry.id, key: effectiveKey, model: model)
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let report):
                    probeVerdict = report.verdict
                    probeReport = report.lines
                case .failure(let error): probeReport = [error.localizedDescription]
                }
                probeRunning = false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("编辑条目")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    state.editShown = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            if let entry = state.editTarget {
                Text("\(entry.id.prefix(8)) · \(entry.summary)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Toggle("允许探测此 provider", isOn: Binding(
                    get: { state.editTarget?.isProbeEnabled ?? true },
                    set: { state.setProbeEnabled(entry.id, enabled: $0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                HStack(spacing: 6) {
                    TextField("模型(逗号分隔)", text: $state.editModelsText)
                        .font(.system(size: 12, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .help(entry.isProbeEnabled ? "留空则不改动模型;填写后逐一自动验证(大小写敏感)" : "已禁用探测，模型名称将直接保存，不做在线验证")
                    Button("勾选…") {
                        state.pickModelsForEdit()
                    }
                    .buttonStyle(.bordered)
                    .disabled(state.isBusy || !entry.isProbeEnabled)
                    .help("探测该端点真实模型列表后勾选,不用手敲逗号")
                }
                HStack(spacing: 8) {
                    Button {
                        probeAuthenticity()
                    } label: {
                        if probeRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("真伪鉴定", systemImage: "checkmark.seal")
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(probeRunning || !entry.isProbeEnabled)
                    .help("能力阶梯探针:数学/计数/逻辑逐级实测该模型的真伪(约 6 次请求)")
                    if let verdict = probeVerdict {
                        Text("实测: \(verdict)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(verdict == "旗舰级" ? Color(red: 0.22, green: 0.58, blue: 0.40) : Color.orange)
                    }
                }
                if !probeReport.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(probeReport.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
                TextField(entry.isProbeEnabled ? "新 key(留空不改动;站方轮换 key 时填这里,保存前会实测)" : "新 key(留空不改动;已禁用探测,直接保存)", text: $state.editKeyText)
                    .font(.system(size: 12, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .help(entry.isProbeEnabled ? "轮换 key:验证通过后自动替换 cc-switch / Magpie / CPA / DSH / Grok 里的旧凭据" : "已禁用探测：直接替换同步目标中的凭据，不做在线验证")
                TextField("名称(可选)", text: $state.editNameText)
                    .font(.system(size: 12))
                    .textFieldStyle(.roundedBorder)
                TextField("备注(可选)", text: $state.editNoteText)
                    .font(.system(size: 12))
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text(entry.isProbeEnabled ? "保存后将自动重新验证，并同步到此条目已导入的目标" : "已禁用探测：直接保存并同步配置，凭据及模型不做在线验证")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") {
                        state.editShown = false
                    }
                    .buttonStyle(.bordered)
                    Button("保存") {
                        state.doEdit()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Main panel

/// 导入主输入框:对占位符对齐做确定性修复 —— 包装 NSTextView 并把
/// textContainerInset / lineFragmentPadding 显式置零,正文与占位符都从视图原点
/// (0,0) 开始绘制,基线天然同行,不依赖任何随 macOS 版本漂移的 SwiftUI 内部值。
/// 占位符由文本视图自身在空文本时 draw(无需 SwiftUI overlay 猜偏移);
/// 拖拽类型注销(文件拖入由面板级 onDrop 接管)。
struct ImportTextView: NSViewRepresentable {
    @Binding var text: String
    var enabled: Bool
    var focus: FocusState<Bool>.Binding
    var placeholder: NSAttributedString

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let tv = PlaceholderTextView()
        tv.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        tv.isRichText = false
        tv.drawsBackground = false
        // 程序化创建的 NSTextView 默认 allowsUndo = false,不开就没有撤销档案
        tv.allowsUndo = true
        tv.isEditable = enabled
        tv.isSelectable = true
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.placeholder = placeholder
        tv.unregisterDraggedTypes()
        tv.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? PlaceholderTextView else { return }
        // 中文输入法组词中(marked text)不得回写:绑定同步会打断组词
        guard !tv.hasMarkedText() else { return }
        if tv.string != text {
            let selected = tv.selectedRanges
            setStringProgrammatically(tv, text)
            tv.selectedRanges = selected
            tv.needsDisplay = true
        }
        tv.isEditable = enabled
        tv.placeholder = placeholder
        if focus.wrappedValue {
            // 聚焦请求与状态复位都推迟到主循环:updateNSView 处于 SwiftUI 视图更新期,
            // 同步改 @FocusState 会触发 "Modifying state during view update" 警告
            DispatchQueue.main.async {
                focus.wrappedValue = false
                tv.window?.makeFirstResponder(tv)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ImportTextView
        init(_ parent: ImportTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
            tv.needsDisplay = true
        }
    }
}

/// 程序化改写(粘贴、导入后清空、拖文件)必须走 shouldChangeText/didChangeText——直接赋
/// tv.string 不登记撤销;而它写完会留一个未闭合撤销组,把后续改写全并进同一档,所以要自己
/// begin/end 收口。仅在没有别人的组开着时接管:去拆键入/粘贴事件内的组会崩
private func setStringProgrammatically(_ tv: NSTextView, _ s: String) {
    let um = tv.undoManager
    let base = um?.groupingLevel ?? 0
    let ours = base == 0
    if ours { um?.beginUndoGrouping() }
    let full = NSRange(location: 0, length: (tv.string as NSString).length)
    if tv.shouldChangeText(in: full, replacementString: s) {
        tv.textStorage?.replaceCharacters(in: full, with: s)
        tv.didChangeText()
    }
    if ours {
        var safety = 4
        while (um?.groupingLevel ?? 0) > base + 1, safety > 0 { um?.endUndoGrouping(); safety -= 1 }
        um?.setActionName("撤销覆盖")
        um?.endUndoGrouping()
    }
}

private final class PlaceholderTextView: NSTextView {
    var placeholder: NSAttributedString = NSAttributedString() {
        didSet { needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            placeholder.draw(in: NSRect(origin: .zero, size: bounds.size))
        }
    }
}

/// 每个惰性项只对应一个标题、分隔线或 Provider，避免跨分组兄弟视图共享滚动定位范围。
private enum HistoryListItem: Identifiable {
    case header(HistorySections.DisplayGroup)
    case separator(HistorySections.Filter)
    case entry(HistoryEntry)

    enum ID: Hashable {
        case header(HistorySections.Filter), separator(HistorySections.Filter), entry(String)
    }
    var id: ID {
        switch self {
        case .header(let group): return .header(group.id)
        case .separator(let filter): return .separator(filter)
        case .entry(let entry): return .entry(entry.id)
        }
    }
    static func items(in page: HistoryPagination.Page, groupCount: Int) -> [HistoryListItem] {
        page.groups.flatMap { group -> [HistoryListItem] in
            var items: [HistoryListItem] = []
            if group.source.title != nil { items.append(.header(group.source)) }
            else if groupCount > 1 { items.append(.separator(group.id)) }
            items.append(contentsOf: group.entries.map { .entry($0) })
            return items
        }
    }
}

struct PanelView: View {
    @ObservedObject var state: AppState
    /// 隔离 UI / 性能夹具直接提供的内存快照；nil 时使用生产历史账本。
    var fixtureHistoryEntries: [HistoryEntry]? = nil
    var startServicesOnAppear = true
    @State private var showStatusDetail = false
    @State private var showBulkDeleteConfirm = false
    @State private var pendingDeletionIDs: [String] = []
    @State private var collapsedHistoryGroups: Set<HistorySections.Filter> = [.quota, .dead]
    @State private var historyPagination = HistoryPagination()
    @State private var historyRevealPulse = 0
    @State private var toastText: String?
    @State private var dropTargeted = false
    @FocusState private var inputFocused: Bool
    @FocusState private var proxyFieldFocused: Bool

    private func showToast(_ s: String) {
        withAnimation(.easeOut(duration: 0.15)) { toastText = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeIn(duration: 0.2)) { toastText = nil }
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        if !state.statusText.isEmpty {
            let ok = state.statusOK
            let accent = ok
                ? Color(red: 0.22, green: 0.58, blue: 0.40)
                : Color(red: 0.78, green: 0.28, blue: 0.24)

            if !showStatusDetail {
                HStack(spacing: 8) {
                    Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(accent)
                        .font(.system(size: 14))
                    Text(state.statusText.components(separatedBy: "\n").first ?? state.statusText)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    let hasDetail = state.statusText.contains("\n") || state.statusText.count > 80
                    if hasDetail {
                        Button("详情") { showStatusDetail = true }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(accent.opacity(0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(accent.opacity(0.28), lineWidth: 1)
                        )
                )
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        Text(state.statusText)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 160)
                    Button("收起") { showStatusDetail = false }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(accent.opacity(0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(accent.opacity(0.28), lineWidth: 1)
                        )
                )
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.35)
            VStack(spacing: 12) {
                inputBlock
                actionRow
                statusArea
                historyBlock
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 600, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            guard startServicesOnAppear else { return }
            DispatchQueue.main.async { inputFocused = true }
            state.scanHealth()
            state.startHealthTimer()
            state.refreshProxyCandidates()
        }
        .onChange(of: state.statusText) { _, newValue in
            if newValue.isEmpty { showStatusDetail = false }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        .sheet(isPresented: $state.modelPickerShown, onDismiss: {
            state.handleModelPickerDismiss()
        }) {
            ModelPickerView(state: state)
        }
        .sheet(isPresented: $state.clashPreviewShown, onDismiss: {
            state.handleClashPreviewDismiss()
        }) {
            ClashPreviewView(state: state)
        }
        .sheet(isPresented: $state.helpShown) {
            HelpView(state: state)
        }
        .sheet(isPresented: $state.cpaAPISheetShown) {
            CPAAPISheet(state: state)
        }
        .sheet(isPresented: $state.updateSheetShown) {
            UpdateSheet(state: state)
        }
        .sheet(isPresented: $state.editShown) {
            EditView(state: state)
        }
        .sheet(isPresented: $state.verifySheetShown) {
            VerifyReportSheet(state: state)
        }
        .sheet(isPresented: $state.settingsShown) {
            SettingsSheet(state: state)
        }
        .overlay(alignment: .top) {
            if let toastText {
                Text(toastText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        Capsule().fill(Color(red: 0.12, green: 0.13, blue: 0.15).opacity(0.92))
                    )
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    private var header: some View {
        // 两行结构:第一行「身份 + 轻工具」,第二行「写入目标 + 网络」。
        // 旧版单行塞 8 个控件,高度参差、主次不分(真实反馈:顶部太挤)。
        // 版本号做成胶囊徽章:用户明确要求版本号常驻可见(比 tagline 有信息量)
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                Text("KeyDrop")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
                Text("v\(Version.currentVersion())")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.secondary.opacity(0.13)))
                Spacer()
                Button {
                    state.helpShown = true
                } label: {
                    Text("?")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("使用说明")
            }
            HStack(spacing: 6) {
                targetChip("cc-switch", on: state.useCC, color: Color(red: 0.22, green: 0.58, blue: 0.40)) {
                    state.toggleUseCC()
                }
                targetChip("Magpie", on: state.useMagpie, color: Color(red: 0.55, green: 0.40, blue: 0.75)) {
                    state.toggleUseMagpie()
                }
                .help("导入到 Magpie；自动识别本机安装，也可在齿轮中设置 Web 管理链接")
                Button { AppDelegateRef.shared?.magpieSettingsAction() } label: {
                    Image(systemName: "gearshape").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Magpie 设置")
                .help("Magpie 连接设置")
                targetChip("Grok", on: state.useGrok, color: Color(red: 0.35, green: 0.45, blue: 0.85)) {
                    state.toggleUseGrok()
                }
                // CPA 芯片:主体点击=开关;齿轮内嵌框内,独立热区=管理 API 配置
                HStack(spacing: 3) {
                    Button {
                        state.toggleUseCPA()
                    } label: {
                        Text("CPA")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(state.useCPA ? Color(red: 0.28, green: 0.48, blue: 0.82) : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    Button {
                        state.openCPAAPI()
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(state.useCPA ? Color(red: 0.28, green: 0.48, blue: 0.82).opacity(0.85) : Color.secondary.opacity(0.85))
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .help("CPA 管理 API 配置:密钥化后 KeyDrop 不触碰 CPA 数据目录,根治「文稿」弹窗")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(state.useCPA ? Color(red: 0.28, green: 0.48, blue: 0.82).opacity(0.14) : Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(state.useCPA ? Color(red: 0.28, green: 0.48, blue: 0.82).opacity(0.35) : Color.clear, lineWidth: 1)
                )
                targetChip("DSH", on: state.useDSH, color: Color(red: 0.85, green: 0.55, blue: 0.15)) {
                    state.toggleUseDSH()
                }
                Spacer(minLength: 8)
                TextField("代理", text: Binding(
                    get: { state.proxyText },
                    set: { state.setProxy($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, design: .monospaced))
                // 150 = 「http://127.0.0.1:7890」21 字符 10pt 等宽全宽 + 余量;
                // 132 时末位数字被裁(真实反馈:7890 只显示到 789)
                .frame(width: 150)
                .focused($proxyFieldFocused)
                .onSubmit { state.commitProxy() }
                .onChange(of: proxyFieldFocused) { _, focused in
                    if !focused { state.commitProxy() }
                }
                .help("本地代理,如 http://127.0.0.1:7890;留空则自动探测本机代理(直连失败时补测,连通后自动填入此框)")
                // 候选下拉:手输仍保留,这里只是把「本机哪些端口真有代理在听」摆出来,
                // 免得用户凭记忆猜端口 —— 没在听的端口置灰不可选,选了必踩空
                Menu {
                    Button { state.setProxy("") } label: {
                        Label("自动(留空)", systemImage: state.proxyText.isEmpty ? "checkmark.circle.fill" : "circle")
                    }
                    Divider()
                    ForEach(state.proxyCandidates) { c in
                        Button { state.pickProxy(c) } label: {
                            HStack(spacing: 8) {
                                Text(c.url)
                                Spacer(minLength: 12)
                                Text(c.alive ? "在听 · \(c.note)" : "未监听")
                                    .font(.system(size: 11))
                                    .foregroundStyle(c.alive ? Color(red: 0.22, green: 0.58, blue: 0.40) : Color.secondary)
                            }
                        }
                        .disabled(!c.alive)
                    }
                    Divider()
                    Button { state.refreshProxyCandidates() } label: {
                        Label(state.proxyProbing ? "探测中…" : "重新探测", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.proxyProbing)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .help("本机在听的代理端口,点一下填进左框;灰色=该端口没有代理在监听。留空 = 直连优先,直连失败才自动探测")
                updateIndicator
                Button {
                    state.settingsShown = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("设置:开机自启 / 检查更新 / 账本迁移(导出/导入) / WebDAV 同步")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    /// 软件更新指示器:cc-switch 风格 —— 无更新时不显示任何东西,
    /// 有新版本才亮绿色 ↑(下载中=百分比,就绪=绿色对勾印章)。
    /// 用户确认的口径:「有新版本的时候才显示」;手动检查走菜单栏「检查更新…」
    @ViewBuilder
    private var updateIndicator: some View {
        switch state.updateState {
        case .available(let v, _, _):
            updateIconButton(
                // 空心圆圈:与 cc-switch 的 UpdateBadge(ArrowUpCircle 描边)同款观感
                systemName: "arrow.up.circle",
                color: Color(red: 0.22, green: 0.58, blue: 0.40),
                help: "新版本 v\(v) 可更新!点击查看并更新")
        case .downloading(_, let p):
            Button {
                state.updateSheetShown = true
            } label: {
                Text("\(Int(p * 100))%")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.22, green: 0.58, blue: 0.40))
            }
            .buttonStyle(.borderless)
            .help("正在下载更新…点击查看详情")
        case .ready(let v):
            updateIconButton(
                systemName: "checkmark.seal.fill",
                color: Color(red: 0.22, green: 0.58, blue: 0.40),
                help: "v\(v) 已下载就绪,点击重启完成更新")
        case .installing:
            ProgressView().controlSize(.mini)
        default:
            EmptyView()
        }
    }

    private func updateIconButton(systemName: String, color: Color, help: String) -> some View {
        Button {
            state.updateSheetShown = true
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
        }
        .buttonStyle(.borderless)
        .help(help)
    }

    private func targetChip(_ title: String, on: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(on ? color : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(on ? color.opacity(0.14) : Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(on ? color.opacity(0.35) : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.borderless)
        .help(on ? "点击关闭写入 \(title)" : "点击开启写入 \(title)")
    }

    static let importPlaceholder: NSAttributedString = {
        let p = NSMutableAttributedString()
        p.append(NSAttributedString(
            string: "粘贴 key / JSON / base64 / curl / 代理链接\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        ))
        p.append(NSAttributedString(
            string: "也可拖入 zip、配置文件或粘贴路径",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        ))
        return p
    }()

    private var inputBlock: some View {
        // 占位符对齐历史:v1.4.35 曾换 TextField(axis:.vertical) 原生 prompt —— 系统
        // 保证与光标同行,但 macOS 上框比内容高时会把文字垂直居中(用户:更难看)。
        // 回退 TextEditor 外观,改用下方 ImportTextView(NSViewRepresentable):
        // textContainerInset/lineFragmentPadding 显式置零,占位符画在同一原点 ——
        // 对齐是确定性的,不再依赖任何随系统版本漂移的内部值
        ImportTextView(
            text: $state.input,
            enabled: !state.isBusy,
            focus: $inputFocused,
            placeholder: Self.importPlaceholder
        )
        .padding(8)
        .frame(minHeight: 72, maxHeight: 96)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    dropTargeted
                        ? Color(red: 0.28, green: 0.48, blue: 0.82)
                        : Color.primary.opacity(0.12),
                    lineWidth: dropTargeted ? 2 : 1
                )
        )
        .animation(.easeOut(duration: 0.15), value: dropTargeted)
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                state.doAdd()
            } label: {
                HStack(spacing: 6) {
                    if state.isBusy {
                        ProgressView()
                            .controlSize(.small)
                        Text(state.busyLabel.isEmpty ? "处理中…" : state.busyLabel)
                    } else {
                        Text("导入")
                    }
                }
                .frame(minWidth: 110)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("provider-import")
            .buttonStyle(.borderedProminent)
            .disabled(state.isBusy || state.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if state.importCanCancel {
                Button("取消导入") { state.cancelImport() }
            }

            Button("仅导入 DSH") { state.importDSHOnly() }
                .disabled(state.isBusy || state.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("用于限定 DSH 客户端的凭据。填写地址、API key 和模型 ID，导入后在 DSH 内验证")

            Button("粘贴") {
                state.input = NSPasteboard.general.string(forType: .string) ?? ""
                inputFocused = true
            }
            .disabled(state.isBusy)
            .help("⌘V 粘贴;⌘↩ 导入")
            Spacer()
            Toggle("允许探测", isOn: $state.importAllowProbes)
                .accessibilityIdentifier("provider-probe-permission")
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .fixedSize()
                .disabled(state.isBusy)
                .help("控制本次导入验证及此 provider 的后续巡检。站方不允许探测时，请在导入前取消勾选；模型需手动填写。")
        }
    }

    private var statusArea: some View {
        Group {
            if state.statusText.isEmpty {
                Color.clear.frame(height: 4)
            } else {
                statusBanner
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: state.statusText.isEmpty)
        .animation(.easeOut(duration: 0.18), value: showStatusDetail)
    }

    private func historyRow(_ e: HistoryEntry) -> some View {
        HistoryRow(
            entry: e,
            refreshing: state.refreshingID == e.id,
            busy: state.isBusy,
            onDelete: { state.doDelete(e.id) },
            onVerify: { id in state.doVerify(id) },
            verifyRunning: state.verifyingID == e.id,
            verifyVerdict: state.verifyVerdicts[e.id] ?? e.verifyVerdict,
            onCopy: { m in
                let copyText = CCSwitchWriter.copyModelName(for: e, model: m)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyText, forType: .string)
                showToast("已复制: \(copyText)")
            },
            onCopyId: { id in
                showToast("已复制 ID: \(id.prefix(8))…")
            },
            onRefresh: { id in state.doRefresh(id) },
            onSyncTarget: { tid, tg in state.doSyncTarget(tid, target: tg) },
            onLaunchApp: { id, cmd in state.doLaunchApp(entryID: id, cmd: cmd) },
            onCopyCurl: {
                guard let url = e.url, let key = Core.shared.extractKey(e), !key.isEmpty else {
                    showToast("缺少 URL 或 key")
                    return
                }
                let model = e.model ?? e.configuredModels.first
                let style: String? = {
                    if let style = e.apiStyle { return style }
                    if e.targets.contains("ccswitch") { return "anthropic" }
                    if let d = e.healthDetail, d.lowercased().contains("anthropic") { return "anthropic" }
                    return nil
                }()
                let curl = APITester.curlCommand(url: url, key: key, model: model, styleHint: style)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(curl, forType: .string)
                showToast("已复制 curl")
            },
            onReimport: { state.doReimport(e.id) },
            onEdit: { state.showEdit(e) },
            highlighted: state.highlightID == e.id && state.highlightPulse > 0,
            onSetProbeEnabled: { id, enabled in
                historyPagination.pin(id)
                let destination: HistorySections.Filter? = {
                    if !enabled { return .probeDisabled }
                    var restored = e
                    restored.probeEnabled = true
                    return HistorySections([restored]).displayGroups().first?.id
                }()
                if let destination { collapsedHistoryGroups.remove(destination) }
                state.setProbeEnabled(id, enabled: enabled)
            },
            probeChanging: state.probeChangingIDs.contains(e.id),
            onSetTags: { id, tags in state.setProviderTags(id, tags: tags) }
        )
    }

    private func historyGroupHeader(_ group: HistorySections.DisplayGroup, expanded: Bool,
                                    onExpand: @escaping () -> Void) -> some View {
        Button {
            if collapsedHistoryGroups.contains(group.id) {
                collapsedHistoryGroups.remove(group.id)
                onExpand()
            } else {
                collapsedHistoryGroups.insert(group.id)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                Text("\(group.title ?? "") · \(group.entries.count)").fontWeight(.semibold)
                Spacer()
                if group.id == .quota { Text("充值后可刷新重试").foregroundStyle(.secondary) }
                if group.id == .dead { Text("最近探测失败，可刷新重试").foregroundStyle(.secondary) }
            }
            .font(.system(size: 10.5))
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
        }
        .buttonStyle(.borderless)
        .disabled(!state.historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || state.historyFilter != .all)
        .accessibilityIdentifier("provider-group-" + group.id.rawValue)
        .padding(.top, 6)
    }

    private var historyBlock: some View {
        let snapshot = fixtureHistoryEntries ?? state.core.history.presentationSnapshot()
        let sections = HistorySections(snapshot, query: state.historyQuery)
        let rows = sections.rows(for: state.historyFilter)
        let groups = sections.displayGroups(for: state.historyFilter)
        let searching = !state.historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let filtered = searching || state.historyFilter != .all
        let collapsed: Set<HistorySections.Filter> = filtered ? [] : collapsedHistoryGroups
        let page = historyPagination.page(in: groups, collapsed: collapsed)
        let items = HistoryListItem.items(in: page, groupCount: groups.count)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TextField("搜名称 / 模型 / 标签 / URL / ID", text: $state.historyQuery)
                        .accessibilityIdentifier("provider-search")
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .disableAutocorrection(true)
                    if !state.historyQuery.isEmpty {
                        Button { state.historyQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("清空搜索")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.05))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 0.8))
                )
                Picker("状态筛选", selection: $state.historyFilter) {
                    ForEach(HistorySections.Filter.allCases, id: \.self) { filter in
                        Text("\(filter.title) · \(sections.rows(for: filter).count)").tag(filter)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
                .help("默认显示全部 Provider；筛选只改变显示，不改变真实验证状态")
                .accessibilityLabel("Provider 状态筛选")
                .accessibilityIdentifier("provider-filter")
            }
            HStack(spacing: 8) {
                Text(filtered ? "显示 \(rows.count) / 共 \(sections.totalCount) 个" : "共 \(sections.totalCount) 个 · 已验证可用 \(sections.okCount) 个")
                Spacer()
                Text("组内最近导入在前")
                if filtered {
                    Button("显示全部") {
                        state.historyQuery = ""
                        state.historyFilter = .all
                    }.buttonStyle(.borderless)
                }
                if state.historyFilter == .dead && !rows.isEmpty {
                    Button("删除筛选结果…") {
                        pendingDeletionIDs = rows.map(\.id)
                        showBulkDeleteConfirm = true
                    }
                    .buttonStyle(.borderless)
                    .disabled(state.isBusy)
                    .confirmationDialog("删除所选 \(pendingDeletionIDs.count) 条记录及其目标配置？",
                                        isPresented: $showBulkDeleteConfirm) {
                        Button("删除这些记录", role: .destructive) { state.clearFailed(ids: pendingDeletionIDs) }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("仅处理当前筛选出的失败记录。暂时失败可以先刷新重试。")
                    }
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            StatusLegend(showUptimeNote: false)
            Text("状态见每条记录；色块为历史探测结果，最右侧为最近一次。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Divider().opacity(0.3)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        Color.clear.frame(height: 0).id("provider-list-top")
                        if rows.isEmpty {
                            VStack(spacing: 6) {
                                Image(systemName: filtered ? "magnifyingglass" : "tray")
                                    .font(.system(size: 22))
                                Text(filtered ? "没有匹配的 Provider" : "暂无 Provider")
                                    .font(.system(size: 12, weight: .medium))
                                Text(filtered ? "调整搜索或状态筛选，或点「显示全部」" : "粘贴 key 后点「导入」，新记录会显示在最上方")
                                    .font(.system(size: 11))
                            }
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 22)
                        }
                        ForEach(items) { item in
                            switch item {
                            case .header(let group):
                                let expanded = !collapsed.contains(group.id)
                                historyGroupHeader(group, expanded: expanded) {
                                    if let first = group.entries.first {
                                        historyPagination.reveal(first.id, in: groups, collapsed: collapsedHistoryGroups)
                                    }
                                }
                            case .separator:
                                Divider().opacity(0.3).padding(.vertical, 6)
                            case .entry(let entry):
                                historyRow(entry)
                                    .background {
                                        if state.highlightID == entry.id {
                                            HistoryRevealAnchor(pulse: historyRevealPulse == state.highlightPulse ? historyRevealPulse : 0)
                                        }
                                    }
                                    .id(entry.id)
                            }
                        }
                        if !rows.isEmpty { historyPageFooter(page) }
                    }
                }
                .frame(maxHeight: .infinity)
                .onChange(of: state.historyFilter) { _, _ in
                    historyPagination.reset()
                    proxy.scrollTo("provider-list-top", anchor: .top)
                }
                .onChange(of: state.historyQuery) { _, _ in
                    historyPagination.reset()
                    proxy.scrollTo("provider-list-top", anchor: .top)
                }
                .onChange(of: state.highlightPulse, initial: true) { _, pulse in
                    guard let id = state.highlightID else { return }
                    if let group = groups.first(where: { $0.entries.contains(where: { $0.id == id }) }) {
                        collapsedHistoryGroups.remove(group.id)
                    }
                    historyRevealPulse = 0
                    historyPagination.reveal(id, in: groups, collapsed: filtered ? [] : collapsedHistoryGroups)
                    // 等清空搜索/筛选、展开所属分组并加载目标所在页后，再定位记录。
                    DispatchQueue.main.async {
                        guard state.highlightID == id, state.highlightPulse == pulse else { return }
                        proxy.scrollTo(id, anchor: .top)
                        historyRevealPulse = pulse
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) {
                        if state.highlightID == id && state.highlightPulse == pulse { state.highlightID = nil }
                    }
                }
            }
        }
    }

    private func historyPageFooter(_ page: HistoryPagination.Page) -> some View {
        let cursor = historyPagination.cursor
        let load = { historyPagination.loadNextPage(after: cursor, totalCount: page.totalCount); return }
        return HStack {
            Spacer()
            if page.hasMore {
                Button("展开分组 \(page.visibleCount) / \(page.totalCount) 条 · 向下滚动加载更多", action: load)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("provider-load-more")
            } else {
                Text("当前展开分组 · 已显示全部 \(page.visibleCount) 条")
            }
            Spacer()
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .padding(.vertical, 10)
        .background(HistoryPageLoadTrigger(cursor: cursor, loadedCount: page.visibleCount,
                                          totalCount: page.totalCount, onLoad: load))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !state.isBusy else { return false }
        var handled = false
        let urlsLock = NSLock()
        var pendingURLs: [URL] = []
        let group = DispatchGroup()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    urlsLock.lock()
                    pendingURLs.append(url)
                    urlsLock.unlock()
                }
                group.leave()
            }
            handled = true
        }
        guard handled else { return false }
        group.notify(queue: .main) {
            guard !state.isBusy, !pendingURLs.isEmpty else { return }
            // 多文件拖入原先每个文件各触发一次 doAdd,第一个置 isBusy 后
            // 其余全被 guard 静默吞掉。单文件仍走路径(Parser 支持 zip/base64);
            // 多文件读文本内容拼接后一次性导入
            if pendingURLs.count == 1 {
                state.input = pendingURLs[0].path
                state.doAdd()
                return
            }
            // 读取放后台:拖入的可能是几十 MB 的文件,在主线程同步读会卡住 UI
            // (面板无响应,进度条也不动)。读完后回主线程赋值并触发导入。
            let urls = pendingURLs
            Task { @MainActor in
                let (contents, skipped) = try await runOffPool { () -> ([String], Int) in
                    var contents: [String] = []
                    var skipped = 0
                    let maxBytes = 8_000_000
                    for u in urls {
                        // 逐文件设上限:二进制 zip 等既读不成文本,大文件还会撑爆内存
                        let size = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int
                        guard size.map({ $0 <= maxBytes }) ?? true,
                              let s = try? String(contentsOf: u, encoding: .utf8), !s.isEmpty else {
                            skipped += 1  // 二进制 zip / 超限文件:无法当文本拼,跳过并提示
                            continue
                        }
                        contents.append(s)
                    }
                    return (contents, skipped)
                }
                guard !state.isBusy else { return }
                if skipped > 0 {
                    state.setStatus("部分拖入文件无法按文本读取(\(skipped) 个,二进制或超过 8MB),已导入其余文件", ok: false)
                }
                guard !contents.isEmpty else {
                    state.setStatus(skipped > 0 ? "拖入的 \(skipped) 个文件均无法按文本读取" : "拖入的文件均无法读取", ok: false)
                    return
                }
                state.input = contents.joined(separator: "\n")
                state.doAdd()
            }
        }
        return handled
    }
}

// MARK: - (end)\n
/// 底部状态格条(uptime status page 行业形态):固定 30 个格子,
/// 一格 = 一个采集周期,**统一高度**,颜色编码可用程度:
/// 绿=通过且快(<3s) 橙=通过偏慢(3-8s) 红=失败 浅灰=该周期未采集。
/// 新数据点从右侧填入,左侧灰格随采集积累逐渐被填满 —— 一屏扫过所有 provider。
/// 悬停单格显示该次探测的时间/延迟/结果
struct MonitorSparkline: View {
    let log: [ProbePoint]
    var slots: Int = 30
    var height: CGFloat = 20
    /// 最新格脉冲动画(status page 惯例:当前采集周期呼吸闪烁)—— 总览大图用
    var pulseLatest = false
    /// 固定格宽:设置后所有格(含未采集灰格)等宽固定,总宽 = slots×cellWidth+(slots-1)×spacing,
    /// 不随行内其他元素/记录数变化(用户反馈:监控条有的宽有的窄)
    var cellWidth: CGFloat? = nil
    var context: String? = nil
    @State private var pulsing = false

    @ViewBuilder
    var body: some View {
        // 行内固定尺寸格条用一个原生视图绘制，避免每模型创建 14 组布局/帮助视图。
        // 总览的自适应宽度和最新格脉冲继续沿用下方 SwiftUI 实现。
        if let cellWidth, !pulseLatest {
            CompactMonitorStrip(log: log, slots: max(0, slots), cellWidth: cellWidth,
                                height: height, context: context)
                .frame(width: CGFloat(max(0, slots)) * cellWidth + CGFloat(max(0, slots - 1)) * 3,
                       height: height)
        } else {
            cells
        }
    }

    private var cells: some View {
        let points = Array(log.suffix(max(0, slots)))
        let pad = max(0, slots) - points.count   // 左侧未采集的灰格(时间轴:最新在右)
        return HStack(spacing: 3) {
            ForEach(0..<max(pad, 0), id: \.self) { _ in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.secondary.opacity(0.13))
                    .frame(width: cellWidth, height: height)
                    .frame(maxWidth: cellWidth == nil ? .infinity : nil)
                    .help((context.map { $0 + " · " } ?? "") + "该周期未采集")
            }
            ForEach(Array(points.enumerated()), id: \.offset) { i, p in
                let isLatest = i == points.count - 1
                StatusCell(point: p, uptime: uptimePercent, height: height,
                           pulse: pulseLatest && isLatest, pulsing: $pulsing,
                           cellWidth: cellWidth, context: context)
            }
        }
    }

    private var uptimePercent: Int? {
        MonitorPresentation.uptimePercent(log)
    }

}

/// 固定宽度格条的原生绘制与逐格帮助；时间字符串仅在真正悬停时生成。
struct CompactMonitorStrip: NSViewRepresentable {
    let log: [ProbePoint]
    let slots: Int
    let cellWidth: CGFloat
    let height: CGFloat
    let context: String?

    func makeNSView(context: Context) -> CompactMonitorStripView {
        CompactMonitorStripView()
    }

    func updateNSView(_ view: CompactMonitorStripView, context: Context) {
        view.configure(log: log, slots: slots, cellWidth: cellWidth, height: height,
                       providerContext: self.context)
    }
}

final class CompactMonitorStripView: NSView, NSViewToolTipOwner {
    private(set) var points: [ProbePoint] = []
    private var slots = 0
    private var cellWidth: CGFloat = 0
    private var cellHeight: CGFloat = 0
    private var providerContext: String?
    private var uptime: Int?
    private var toolTipSlots: [NSView.ToolTipTag: Int] = [:]
    private var toolTipBounds = NSRect.zero

    override var isFlipped: Bool { true }

    func configure(log: [ProbePoint], slots: Int, cellWidth: CGFloat, height: CGFloat,
                   providerContext: String?) {
        let points = Array(log.suffix(max(0, slots)))
        let uptime = MonitorPresentation.uptimePercent(log)
        guard self.points != points || self.slots != slots || self.cellWidth != cellWidth
                || cellHeight != height || self.providerContext != providerContext || self.uptime != uptime else { return }
        self.points = points
        self.slots = max(0, slots)
        self.cellWidth = cellWidth
        cellHeight = height
        self.providerContext = providerContext
        self.uptime = uptime
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel((providerContext.map { $0 + " · " } ?? "") + "历史探测记录")
        setAccessibilityValue("\(self.slots) 个采样周期" + (uptime.map { " · 通过率 \($0)%" } ?? " · 尚无探测记录"))
        rebuildToolTips()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if toolTipBounds != bounds { rebuildToolTips() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if toolTipBounds != bounds { rebuildToolTips() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func cellRect(_ index: Int) -> NSRect {
        NSRect(x: CGFloat(index) * (cellWidth + 3), y: 0, width: cellWidth, height: cellHeight)
    }

    private func rebuildToolTips() {
        removeAllToolTips()
        toolTipSlots.removeAll(keepingCapacity: true)
        toolTipBounds = bounds
        for index in 0..<slots {
            let rect = cellRect(index).intersection(bounds)
            if !rect.isEmpty { toolTipSlots[addToolTip(rect, owner: self, userData: nil)] = index }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let padding = slots - points.count
        for index in 0..<slots {
            let rect = cellRect(index)
            guard rect.intersects(dirtyRect) else { continue }
            let color = index < padding ? StatusCell.pending : StatusCell.cellColor(points[index - padding])
            NSColor(color).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
        }
    }

    func tooltip(forSlot index: Int) -> String {
        guard index >= 0, index < slots else { return "" }
        let prefix = providerContext.map { $0 + " · " } ?? ""
        let pointIndex = index - (slots - points.count)
        guard pointIndex >= 0 else { return prefix + "该周期未采集" }
        return prefix + StatusCell.hoverText(points[pointIndex], uptime: uptime)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag,
              point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        toolTipSlots[tag].map { tooltip(forSlot: $0) } ?? ""
    }
}

/// 单个状态格:颜色编码 + 最新格脉冲(当前采集周期呼吸闪烁,status page 惯例)
struct StatusCell: View {
    let point: ProbePoint
    let uptime: Int?
    let height: CGFloat
    let pulse: Bool
    @Binding var pulsing: Bool
    /// 固定格宽(nil = 弹性填满,总览大图用)
    var cellWidth: CGFloat? = nil
    var context: String? = nil

    var body: some View {
        let base = RoundedRectangle(cornerRadius: 2)
            .fill(Self.cellColor(point))
            .frame(width: cellWidth, height: height)
            .frame(maxWidth: cellWidth == nil ? .infinity : nil)
            .frame(height: height)
        Group {
            if pulse {
                base.overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(Self.cellColor(point).opacity(pulsing ? 0.9 : 0.15),
                                      lineWidth: 1.5)
                )
                .onAppear {
                    withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                        pulsing = true
                    }
                }
            } else {
                base
            }
        }
        .help((context.map { $0 + " · " } ?? "") + Self.hoverText(point, uptime: uptime))
    }

    // 状态色唯一事实源，图例(StatusLegend)从这里引用。
    static let okFast    = Color(red: 0.30, green: 0.66, blue: 0.42)   // 绿:通过且 <3s
    static let okSlow    = Color(red: 0.88, green: 0.62, blue: 0.20)   // 橙:通过但 3-8s
    // 紫:通过但 ≥8s。曾用与失败几乎相同的红(0.82,0.35,0.25),用户看到整条红
    // 以为什么时候都挂了,实际 uptime 100% —— 两红无法区分,换成紫
    static let okTooSlow = Color(red: 0.62, green: 0.46, blue: 0.85)
    static let okUntimed = Color(red: 0.29, green: 0.57, blue: 0.78)
    static let fail      = Color(red: 0.80, green: 0.28, blue: 0.24)   // 红:探测失败
    static let pending   = Color.secondary.opacity(0.13)               // 灰:未采集

    static func cellColor(_ p: ProbePoint) -> Color {
        if !MonitorPresentation.passed(p) { return fail }
        guard let ms = p.ms else { return okUntimed }
        if ms < 3000 { return okFast }
        if ms < 8000 { return okSlow }
        return okTooSlow
    }

    private static let hoverTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    static func hoverText(_ p: ProbePoint, uptime: Int?) -> String {
        let time = hoverTimeFormatter.string(from: Date(timeIntervalSince1970: p.t))
        let up = uptime.map { " · uptime \($0)%" } ?? ""
        let cpa = p.cpa.map { $0 ? " · CPA 链路通过" : " · CPA 链路失败" } ?? " · 本次未测 CPA"
        if p.ok, let ms = p.ms, ms.isFinite, ms >= 0, ms < 1e9 {
            let speed = ms < 3000 ? "" : (ms < 8000 ? "(慢)" : "(很慢)")
            return "\(time) · 上游通过\(speed) · \(Int(ms)) ms\(cpa)\(up)"
        }
        return "\(time) · \(p.ok ? "上游通过（未记录延迟）" : "上游探测失败")\(cpa)\(up)"
    }
}

/// 状态格颜色图例:格条是「通过与否 × 延迟快慢」双维编码,而 uptime 只数通过与否
/// —— 不标注的话「全黄/全紫也 100%」看起来像算错(真实反馈)
struct UpdateSheet: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("软件更新")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text("当前 v\(Updater.currentVersion())")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            switch state.updateState {
            case .idle, .upToDate:
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .foregroundStyle(Color(red: 0.22, green: 0.58, blue: 0.40))
                    Text("已是最新版本")
                    Button("检查更新") { Updater.shared.checkForUpdates(force: true) }
                        .controlSize(.small)
                }
                .font(.system(size: 12))
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在检查更新…").font(.system(size: 12))
                }
            case .failed(let msg):
                VStack(alignment: .leading, spacing: 8) {
                    Text(msg).font(.system(size: 12)).foregroundStyle(.red)
                    Button("重试") { Updater.shared.checkForUpdates(force: true) }
                        .controlSize(.small)
                }
            case .available(let version, _, let notes):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.circle")
                            .foregroundStyle(Color(red: 0.22, green: 0.58, blue: 0.40))
                        Text("v\(version) 可更新")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    if !notes.isEmpty {
                        ScrollView {
                            Text(notes)
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 140)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                    }
                    Button {
                        Updater.shared.startDownload()
                    } label: {
                        Text("下载更新").frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            case .downloading(let version, let progress):
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("正在下载 v\(version)").font(.system(size: 12))
                        Spacer()
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    ProgressView(value: progress)
                    HStack {
                        Spacer()
                        Button("取消") { Updater.shared.cancelDownload() }
                            .controlSize(.small)
                    }
                }
            case .ready(let version):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color(red: 0.22, green: 0.58, blue: 0.40))
                        Text("v\(version) 已下载就绪")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text("点击后将替换应用并自动重启,当前会话即结束。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Button {
                        Updater.shared.applyUpdate()
                    } label: {
                        Text("重启完成更新").frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("安装中,应用即将重启…").font(.system(size: 12))
                }
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}


struct StatusLegend: View {
    var showUptimeNote = true

    var body: some View {
        HStack(spacing: 10) {
            cell(StatusCell.okFast, "通过 <3s")
            cell(StatusCell.okSlow, "通过 3-8s")
            cell(StatusCell.okTooSlow, "通过 ≥8s(慢)")
            cell(StatusCell.okUntimed, "通过（无耗时）")
            cell(StatusCell.fail, "失败")
            cell(Color.secondary.opacity(0.13), "未采集")
            if showUptimeNote {
                Spacer(minLength: 0)
                Text("% = 通过占比(uptime)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func cell(_ c: Color, _ label: String) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 2).fill(c)
                .frame(width: 9, height: 9)
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
        }
        .help("格条颜色 = 通过与否 + 延迟快慢；CPA 链路失败计为失败。全黄/全紫表示通过但较慢，通过率仍为 100%")
    }
}


// MARK: - 监控图(sub2api channelmonitor 思路:探针历史 + 趋势展示)


/// 单条目的延迟趋势图 + 探测明细。数据源 = probeLog(每条目滚动 30 点)


/// CPA 管理 API 配置:密钥 + 可选地址;保存时实测 GET config.yaml 验证
struct CPAAPISheet: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CPA 管理 API").font(.system(size: 13, weight: .semibold))
            Text("配置后,KeyDrop 对 CPA 的全部读写经管理 API(127.0.0.1:8317),不再直接触碰 CPA 数据目录文件——若该目录在「文稿」下,权限弹窗从此消失。密钥即管理面板登录口令。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("管理密钥", text: $state.cpaAPIKeyInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            TextField("API 地址(默认 http://127.0.0.1:8317)", text: $state.cpaAPIBaseInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            if !state.cpaAPIStatus.isEmpty {
                Text(state.cpaAPIStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(state.cpaAPIOk ? Color.green : Color.red)
            }
            HStack {
                Button("保存并测试") { state.saveCPAAPI() }
                    .keyboardShortcut(.defaultAction)
                Button("清除(回到文件模式)") { state.clearCPAAPI() }
                Spacer()
                Button("关闭") { state.cpaAPISheetShown = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 400)
    }
}

/// 设置面板:把右键菜单里"藏着的"能力全部收进界面(用户反馈:一般人找不到入口)。
/// 分三组:通用(开机自启/检查更新) / 账本迁移(导出/导入,走 AppDelegate 既有流程) /
/// WebDAV 同步(URL/账号/密码/加密口令 + 推送/拉取)。
struct SettingsSheet: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var loginOn = AppDelegateRef.shared?.loginEnabled() ?? false
    @State private var davURL = Prefs.shared.webdavURL ?? ""
    @State private var davUser = Prefs.shared.webdavUser ?? ""
    @State private var davPass = Prefs.shared.webdavPass ?? ""
    @State private var davExportPass = Prefs.shared.webdavExportPass ?? ""
    @State private var davStatus = ""
    @State private var syncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("设置").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.bordered).controlSize(.small)
            }

            Text("通用").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Toggle("开机自启", isOn: Binding(
                get: { AppDelegateRef.shared?.loginEnabled() ?? false },
                set: { _ in AppDelegateRef.shared?.toggleLogin() }
            ))
            .toggleStyle(.checkbox)
            Button("检查更新…") {
                Updater.shared.checkForUpdates(force: true)
                davStatus = "已发起检查更新,结果见菜单栏"
            }
            .buttonStyle(.bordered).controlSize(.small)

            Divider()

            Text("账本迁移(换机器用)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("导出账本…") { AppDelegateRef.shared?.exportLedgerAction() }
                Button("导入账本…") { AppDelegateRef.shared?.importLedgerAction() }
            }
            .buttonStyle(.bordered).controlSize(.small)
            Text("导出为端到端加密文件;导入按 id 合并并自动产物重放(本机已有条目不覆盖)")
                .font(.system(size: 10)).foregroundStyle(.secondary)

            Divider()

            Text("WebDAV 同步").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            HStack {
                Text("目录 URL").font(.system(size: 11)).frame(width: 80, alignment: .trailing)
                TextField("https://dav.jianguoyun.com/dav/keydrop", text: $davURL)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
            }
            HStack {
                Text("账号").font(.system(size: 11)).frame(width: 80, alignment: .trailing)
                TextField("user@example.com", text: $davUser)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
            }
            HStack {
                Text("密码(应用密码)").font(.system(size: 11)).frame(width: 80, alignment: .trailing)
                SecureField("粘贴坚果云应用密码", text: $davPass)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
            }
            HStack {
                Text("加密口令(≥8 位)").font(.system(size: 11)).frame(width: 80, alignment: .trailing)
                SecureField("自己定一个,两台机器一致", text: $davExportPass)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
            }
            Text("口令仅存本机;WebDAV 服务端只见密文。兼容坚果云等标准 WebDAV。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            Toggle("自动拉取(订阅端:远端有更新时自动合并+产物重放)", isOn: Binding(
                get: { Prefs.shared.webdavAutoPull },
                set: { Prefs.shared.webdavAutoPull = $0; try? Prefs.shared.save() }
            ))
            .toggleStyle(.checkbox)
            Toggle("自动推送(维护端:账本内容变化时自动覆盖远端)", isOn: Binding(
                get: { Prefs.shared.webdavAutoPush },
                set: { Prefs.shared.webdavAutoPush = $0; try? Prefs.shared.save() }
            ))
            .toggleStyle(.checkbox)
            Text("口径:共享发起者只开自动推送,接收者只开自动拉取 —— 单向 feed,不会互相覆盖。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("保存设置") { saveWebDAV() }
                Button("推送到 WebDAV") { sync(push: true) }
                Button("从 WebDAV 拉取") { sync(push: false) }
                    .disabled(syncing)
                if syncing { ProgressView().controlSize(.mini) }
            }
            .buttonStyle(.bordered).controlSize(.small)
            if !davStatus.isEmpty {
                Text(davStatus).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 470)
    }

    private func saveWebDAV() {
        let url = davURL.trimmingCharacters(in: .whitespaces)
        guard url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") else {
            davStatus = "⚠ 目录 URL 必须以 http(s):// 开头"; return
        }
        guard !davUser.trimmingCharacters(in: .whitespaces).isEmpty else {
            davStatus = "⚠ 账号未填写(坚果云注册邮箱)"; return
        }
        guard !davPass.isEmpty else {
            davStatus = "⚠ 应用密码未填写(坚果云网页版安全选项里生成)"; return
        }
        guard davExportPass.count >= 8 else {
            davStatus = "⚠ 加密口令至少 8 位(自己定,两台机器一致)"; return
        }
        Prefs.shared.webdavURL = url
        Prefs.shared.webdavUser = davUser.trimmingCharacters(in: .whitespaces)
        Prefs.shared.webdavPass = davPass
        Prefs.shared.webdavExportPass = davExportPass
        try? Prefs.shared.save()
        davStatus = "✓ WebDAV 设置已保存"
    }

    private func sync(push: Bool) {
        guard davURL.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http") else {
            davStatus = "⚠ 请先填写并保存 WebDAV 目录 URL"; return
        }
        guard davExportPass.count >= 8 else {
            davStatus = "⚠ 请先设置加密口令(≥8 位)并保存"; return
        }
        saveWebDAV()
        syncing = true
        davStatus = push ? "推送中…" : "拉取中…"
        DispatchQueue.global(qos: .userInitiated).async {
            let msg: String
            do {
                msg = push ? try Core.shared.webdavPush() : try Core.shared.webdavPull()
            } catch {
                msg = "✗ \(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                davStatus = msg
                syncing = false
            }
        }
    }
}

// 仅在分页页尾真正进入当前列表的可见区域时加载；LazyVStack 的预创建不算触底。
struct HistoryPageLoadTrigger: NSViewRepresentable {
    let cursor: HistoryPagination.Cursor
    let loadedCount: Int
    let totalCount: Int
    let onLoad: () -> Void

    func makeNSView(context: Context) -> HistoryPageLoadView { HistoryPageLoadView() }
    func updateNSView(_ view: HistoryPageLoadView, context: Context) {
        view.configure(cursor: cursor, loadedCount: loadedCount, totalCount: totalCount, onLoad: onLoad)
    }
    static func dismantleNSView(_ view: HistoryPageLoadView, coordinator: ()) { view.stopObserving() }
}

final class HistoryPageLoadView: NSView {
    private var cursor: HistoryPagination.Cursor?
    private(set) var loadedCount = 0
    private(set) var totalCount = 0
    private var onLoad: (() -> Void)?
    private weak var clip: NSClipView?
    private var observer: NSObjectProtocol?
    private var requested = false
    private var checkPending = false

    func configure(cursor: HistoryPagination.Cursor, loadedCount: Int, totalCount: Int,
                   onLoad: @escaping () -> Void) {
        if self.cursor != cursor { requested = false }
        self.cursor = cursor
        self.loadedCount = loadedCount
        self.totalCount = totalCount
        self.onLoad = onLoad
        if loadedCount >= totalCount { stopObserving() }
        else { scheduleCheck() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scheduleCheck() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); scheduleCheck() }
    override func layout() { super.layout(); scheduleCheck() }
    override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(point); scheduleCheck() }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); scheduleCheck() }

    func stopObserving() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        clip = nil
        onLoad = nil
    }

    private func scheduleCheck() {
        guard !checkPending, onLoad != nil, loadedCount < totalCount else { return }
        checkPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.checkPending = false
            guard self.onLoad != nil, self.loadedCount < self.totalCount else { return }
            let currentClip = self.enclosingScrollView?.contentView
            if self.clip !== currentClip {
                if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
                self.clip = currentClip
                self.observer = currentClip.map { clip in
                    clip.postsBoundsChangedNotifications = true
                    return NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                        object: clip, queue: .main) { [weak self] _ in self?.scheduleCheck() }
                }
            }
            guard !self.requested, self.loadedCount < self.totalCount,
                  self.window != nil, !self.isHiddenOrHasHiddenAncestor, !self.bounds.isEmpty,
                  let clip = currentClip, self.convert(self.bounds, to: clip).intersects(clip.bounds) else { return }
            self.requested = true
            self.onLoad?()
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// ScrollViewReader 先加载远处的惰性行，再按实际布局补齐被高度估算裁掉的行首。
/// 仅高亮记录带此锚点；一次定位只校正一次，不在用户滚动时持续吸附。
private struct HistoryRevealAnchor: NSViewRepresentable {
    let pulse: Int
    func makeNSView(context: Context) -> HistoryRevealAnchorView { HistoryRevealAnchorView() }
    func updateNSView(_ view: HistoryRevealAnchorView, context: Context) { view.configure(pulse: pulse) }
    static func dismantleNSView(_ view: HistoryRevealAnchorView, coordinator: ()) { view.configure(pulse: 0) }
}

private final class HistoryRevealAnchorView: NSView {
    private var pulse = 0
    private var completedPulse = 0
    private var pending = false
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(pulse: Int) { self.pulse = pulse; scheduleAlignment() }
    override func layout() { super.layout(); scheduleAlignment() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scheduleAlignment() }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); scheduleAlignment() }

    private func scheduleAlignment() {
        guard pulse > 0, pulse != completedPulse, !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            guard self.pulse > 0, self.pulse != self.completedPulse, let window = self.window,
                  !self.bounds.isEmpty else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            let header = NSRect(x: self.bounds.minX, y: self.bounds.minY,
                                width: self.bounds.width, height: min(32, self.bounds.height))
            self.scrollToVisible(header)
            self.completedPulse = self.pulse
        }
    }
}
