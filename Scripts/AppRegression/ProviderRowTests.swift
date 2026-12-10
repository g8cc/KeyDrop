import AppKit
import KeyDropCore

// 在离屏窗口内提供局部事件序列，不向桌面或用户应用投递鼠标事件。
private final class ProviderEventTestWindow: NSWindow {
    var events: [NSEvent] = []
    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue: Bool) -> NSEvent? {
        guard !events.isEmpty else { return nil }
        return dequeue ? events.removeFirst() : events.first
    }
}

// 使用实际原生控件和模拟回调，不启动探测、不改用户剪贴板或同步目标。
@MainActor
func runProviderRowTests() {
    var events: [String] = []
    var entry = HistoryEntry(id: "native-provider-fixture", ts: 1, raw: "", format: "test",
                             name: "原生行测试", url: "https://native-fixture.invalid/v1",
                             model: "gpt-fixture", models: ["gpt-fixture", "reasoner-fixture"],
                             key: "sk-native-fixture", keyMasked: "sk-…", targets: ["cpa"],
                             ccProviderID: nil, ccRenamedFrom: nil, ccRenamedTo: nil,
                             cpaConfigPath: nil, status: "active", health: "ok", healthAt: 1)
    entry.modelProbeLog = ["gpt-fixture": [ProbePoint(t: 1, ms: 120, ok: true, cpa: false)]]
    entry.models = ["gpt-fixture", "Xing-Video2.1", "reasoner-fixture"]
    entry.model = "gpt-fixture"
    entry.modelProbeLog?["Xing-Video2.1"] = [ProbePoint(t: 1, ms: 120, ok: true)] // Legacy text sample is not video evidence.
    entry.tags = ["本地风险标记", "待确认", "长标签", "第四个标签"]
    entry.ccMissing = true
    func fixture(_ entry: HistoryEntry, busy: Bool = false, refreshing: Bool = false,
                 verifying: Bool = false, changing: Bool = false) -> HistoryRow {
        let id = entry.id
        return HistoryRow(entry: entry, refreshing: refreshing, busy: busy,
                          onDelete: { events.append("delete:\(id)") },
                          onVerify: { events.append("verify:\($0)") }, verifyRunning: verifying,
                          onCopy: { events.append("copy:\($0)") }, onCopyId: { events.append("id:\($0)") },
                          onRefresh: { events.append("refresh:\($0)") },
                          onSyncTarget: { events.append("sync:\($0):\($1)") },
                          onLaunchApp: { events.append("launch:\($0):\($1)") },
                          onCopyCurl: { events.append("curl:\(id)") },
                          onReimport: { events.append("reimport:\(id)") },
                          onEdit: { events.append("edit:\(id)") }, highlighted: false,
                          onSetProbeEnabled: { events.append("probe:\($0):\($1)") }, probeChanging: changing,
                          onSetTags: { events.append("tags:\($0):\($1.joined(separator: ","))") })
    }
    let view = ProviderRowView(frame: .zero)
    func configure(_ entry: HistoryEntry, busy: Bool = false, refreshing: Bool = false,
                   verifying: Bool = false, changing: Bool = false) {
        view.configure(fixture(entry, busy: busy, refreshing: refreshing, verifying: verifying, changing: changing)) {
            events.append("confirm:\(entry.id)")
        }
        view.frame = NSRect(x: 0, y: 0, width: 800, height: view.height(for: 800))
        view.layoutSubtreeIfNeeded()
    }
    func press(_ action: ProviderRowAction) { _ = view.buttons[action]?.accessibilityPerformPress() }
    func invoke(_ item: NSMenuItem) {
        if let action = item.action { _ = NSApp.sendAction(action, to: item.target, from: item) }
    }
    configure(entry)
    check(view.modelRows.count == 3 && view.modelRows[0].strip.points.count == 1,
          "原生行保留全部模型和历史格条")
    check(view.modelRows[0].strip.tooltip(forSlot: 13).contains("CPA 链路失败"),
          "原生行仍提供逐格 CPA 失败提示")
    check(view.modelRows.count == 3 && view.modelRows[1].strip.points.isEmpty
          && view.modelRows[1].uptimeLabel.isHidden
          && view.modelRows[1].strip.tooltip(forSlot: 13).contains("需对应接口验证"),
          "历史文本样本不会显示成视频能力探测结果")
    check(view.buttons[.copyCurl]?.opensMenuOnHold == true && view.buttons[.copyMenu]?.makeMenu != nil,
          "curl 保留主操作、长按菜单和独立下拉入口")
    for action: ProviderRowAction in [.verify, .refresh, .edit, .copyCurl, .reimport, .probe, .launch, .delete] { press(action) }
    for event in ["verify:\(entry.id)", "refresh:\(entry.id)", "edit:\(entry.id)", "curl:\(entry.id)",
                  "reimport:\(entry.id)", "probe:\(entry.id):false", "launch:\(entry.id):opencode", "confirm:\(entry.id)"] {
        check(events.contains(event), "原生操作路由正确：\(event)")
    }
    check(!events.contains("delete:\(entry.id)"), "删除按钮先请求确认，不直接删除")
    check(view.toolTip == entry.richTooltip, "原生行保留完整 Provider 悬浮说明")
    _ = view.modelRows[2].copyButton.accessibilityPerformPress()
    check(events.last == "copy:reasoner-fixture", "模型点击保留原有复制回调")
    let copyMenu = view.copyMenu()
    invoke(copyMenu.items[0]); check(events.last == "copy:\(entry.url!)", "复制菜单返回 BaseURL")
    invoke(copyMenu.items[1]); check(events.last == "copy:sk-native-fixture", "复制菜单返回凭据")
    if let models = copyMenu.items.last?.submenu {
        check(models.items.count == entry.configuredModels.count, "复制子菜单包含全部模型")
        for (item, model) in zip(models.items, entry.configuredModels) {
            invoke(item)
            check(events.last == "copy:\(CCSwitchWriter.copyModelName(for: entry, model: model))", "菜单模型名与复制结果一致")
        }
    } else { check(false, "复制菜单有模型子菜单") }
    let sync = view.syncMenu()
    for (item, target) in zip(sync.items.dropFirst(), ["ccswitch", "cpa", "dsh", "grok", "magpie"]) {
        invoke(item); check(events.last == "sync:\(entry.id):\(target)", "同步菜单路由 \(target)")
    }
    view.saveTags(["已标记"])
    check(events.last == "tags:\(entry.id):已标记", "标签保存调用当前 Provider 回调")
    configure(entry, busy: true)
    events.removeAll()
    for action: ProviderRowAction in [.verify, .refresh, .edit, .copyCurl, .reimport, .launch, .delete, .tags] {
        check(view.buttons[action]?.isEnabled == false, "忙碌时禁用 \(action)")
        press(action)
    }
    view.saveTags(["忙碌中不保存"])
    check(events.isEmpty, "禁用控件及标签保存不会触发操作")
    press(.probe)
    check(events == ["probe:\(entry.id):false"], "有探测在执行时仍允许停止探测")
    configure(entry, refreshing: true, verifying: true, changing: true)
    check(view.buttons[.refresh]?.isEnabled == false && view.buttons[.verify]?.isEnabled == false
          && view.buttons[.probe]?.isEnabled == false, "正在执行的操作不能重复触发")
    entry.probeEnabled = false
    configure(entry)
    check(view.buttons[.probe]?.accessibilityLabel() == "恢复此 provider 探测"
          && view.buttons[.refresh]?.isEnabled == false && view.buttons[.verify]?.isEnabled == false,
          "停探测仅切换按钮，并禁用主动探测入口")
    check(view.modelRows.count == 3 && !view.modelRows[0].strip.points.isEmpty,
          "停止探测保留行、模型和历史结果")
    events.removeAll(); press(.probe)
    check(events == ["probe:\(entry.id):true"], "恢复探测传递正确状态")
    entry.id = "updated-native-fixture"
    configure(entry)
    events.removeAll(); press(.edit); press(.delete); view.saveTags(["更新"])
    check(events == ["edit:\(entry.id)", "confirm:\(entry.id)", "tags:\(entry.id):更新"],
          "行复用后操作、删除确认和标签均使用最新回调")
    for (targets, command) in [(["grok"], "grok"), (["ccswitch-opencode"], "opencode"),
                               (["ccswitch-codex"], "codex"), (["ccswitch"], "claude")] {
        entry.targets = targets
        configure(entry)
        events.removeAll(); press(.launch)
        check(events == ["launch:\(entry.id):\(command)"], "原生启动按钮保留 \(command) 路由")
    }
    entry.status = "deleted"
    configure(entry)
    check(view.buttons.filter { $0.key != .copyID && $0.key != .tags }.values.allSatisfy(\.isHidden),
          "已删除行隐藏主动操作")
    entry.status = "active"; entry.format = "dsh-only"; entry.targets = ["dsh"]
    configure(entry)
    events.removeAll(); press(.sync)
    check(events == ["sync:\(entry.id):dsh"] && view.buttons[.probe]?.isHidden == true,
          "DSH-only 保留重新同步且不出现探测入口")
    entry.format = "test"; entry.probeEnabled = true; entry.targets = []
    entry.models = (0..<26).map { "long-model-\($0)" }
    entry.model = entry.models?.first
    configure(entry)
    let wide = view.height(for: 1060), narrow = view.height(for: 600)
    check(view.modelRows.count == 26 && narrow >= wide && wide > 26 * 20,
          "长模型行完整计高，窄窗口不会缩小内容高度")
    view.frame.size = NSSize(width: 600, height: narrow); view.layoutSubtreeIfNeeded()
    check(view.modelRows.last!.frame.maxY <= view.bounds.maxY, "末个模型仍在原生行边界内")

    let control = ProviderActionButton()
    control.frame = NSRect(x: 0, y: 0, width: 24, height: 20)
    let window = ProviderEventTestWindow(contentRect: control.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = control
    var presses = 0
    control.perform = { presses += 1 }
    func mouse(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    }
    window.events = [mouse(.leftMouseUp, NSPoint(x: 12, y: 10))]
    control.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 12, y: 10)))
    check(presses == 1, "原生控件鼠标点击执行一次")
    window.events = [mouse(.leftMouseDragged, NSPoint(x: 50, y: 10)), mouse(.leftMouseUp, NSPoint(x: 50, y: 10))]
    control.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 12, y: 10)))
    check(presses == 1, "拖出按钮后松开不会误触发")
    let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                windowNumber: window.windowNumber, context: nil, characters: " ",
                                charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
    control.keyDown(with: space)
    check(presses == 2 && control.accessibilityRole() == .button, "支持键盘空格及无障碍按钮语义")
    var menusOpened = 0
    control.opensMenuOnHold = true
    control.makeMenu = { menusOpened += 1; return NSMenu() }
    control.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 12, y: 10)))
    check(menusOpened == 1 && presses == 2, "长按只打开菜单，不重复执行主操作")
    if let symbol = ProviderRowView.symbol("pause.circle") {
        let raster = control.renderedSymbol(symbol, tint: .systemRed)
        if let bitmap = raster.representations.first as? NSBitmapImageRep {
            var minX = bitmap.pixelsWide, maxX = -1
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                    minX = min(minX, x); maxX = max(maxX, x)
                }
            }
            check(maxX - minX > bitmap.pixelsWide / 2 && bitmap.size == symbol.size,
                  "图标缓存按屏幕倍率完整绘制，不缩成半尺寸")
        } else { check(false, "图标缓存生成位图") }
        check(raster === control.renderedSymbol(symbol, tint: .systemRed), "相同图标、颜色及倍率复用缓存")
    } else { check(false, "可读取系统图标") }
    control.isEnabled = false
    control.keyDown(with: space)
    check(!control.accessibilityPerformPress() && presses == 2 && !control.isAccessibilityEnabled(),
          "禁用状态阻止键盘及无障碍触发")
    var lightColor: NSColor?, darkColor: NSColor?
    func strongestPixel(_ image: NSImage) -> NSColor? {
        guard let bitmap = image.representations.first as? NSBitmapImageRep else { return nil }
        var result: NSColor?
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let color = bitmap.colorAt(x: x, y: y)
                if (color?.alphaComponent ?? 0) > (result?.alphaComponent ?? 0) { result = color }
            }
        }
        return result
    }
    if let symbol = ProviderRowView.symbol("pause.circle") {
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            lightColor = strongestPixel(control.renderedSymbol(symbol, tint: .secondaryLabelColor))
        }
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            darkColor = strongestPixel(control.renderedSymbol(symbol, tint: .secondaryLabelColor))
        }
    }
    check((lightColor?.redComponent ?? 1) < 0.1 && (darkColor?.redComponent ?? 0) > 0.9,
          "图标缓存随明暗外观使用不同颜色")
    check((lightColor?.alphaComponent ?? 0) > 0.45 && (darkColor?.alphaComponent ?? 0) > 0.5,
          "半透明图标不重复应用 alpha，保持正常对比度")
    check(!window.isVisible, "原生操作回归始终保持离屏")
}
