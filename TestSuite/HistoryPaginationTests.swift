import Foundation
import KeyDropCore

enum HistoryPaginationTests {
    static func run(_ h: Harness) {
        func fixture(_ count: Int, health: String = "ok", prefix: String = "paged") -> [HistoryEntry] {
            (0..<count).map { i in
                var e = HistoryTests.entry("\(prefix)-\(i)", ts: Double(count - i))
                e.url = "https://fixture-\(i).invalid/v1"
                e.model = "fixture-model"
                e.modelProbeLog = ["fixture-model": [ProbePoint(t: 10, ms: 1, ok: true)]]
                e.health = health
                e.healthAt = 10
                e.targets = []
                return e
            }
        }
        h.runSuite("HistoryPagination.incremental pages preserve all records") { t in
            let records = fixture(134)
            let groups = HistorySections(records).displayGroups()
            var pagination = HistoryPagination()
            var previous: [String] = []
            var counts: [Int] = []
            repeat {
                let page = pagination.page(in: groups)
                let ids = page.groups.flatMap(\.entries).map(\.id)
                counts.append(ids.count)
                t.equal(Array(ids.prefix(previous.count)), previous, "追加分页不能打乱已加载记录")
                t.equal(Set(ids).count, ids.count, "分页不能重复行")
                t.equal(page.visibleCount, ids.count)
                t.equal(page.totalCount, 134, "分页不截掉完整匹配总数")
                t.equal(page.groups.first?.source.entries.count, 134, "标题计数仍使用完整分组")
                previous = ids
                let cursor = pagination.cursor
                guard pagination.loadNextPage(after: cursor, totalCount: page.totalCount) else { break }
                t.expect(!pagination.loadNextPage(after: cursor, totalCount: page.totalCount), "同页重复触发不能连跳多页")
            } while true
            t.equal(counts, [20, 40, 60, 80, 100, 120, 134], "首次和后续批次限制为 20 条")
            t.equal(previous, records.map(\.id), "连续加载覆盖全部记录且顺序不变")
            t.expect(!pagination.page(in: groups).hasMore, "末页停止加载")
        }
        h.runSuite("HistoryPagination.groups filters search and reveal") { t in
            var disabled = fixture(4, prefix: "disabled")
            for i in disabled.indices { disabled[i].probeEnabled = false }
            var attention = fixture(3, prefix: "partial")
            for i in attention.indices {
                attention[i].models = ["fixture-model", "fixture-failed"]
                attention[i].modelProbeLog?["fixture-failed"] = [ProbePoint(t: 10, ms: nil, ok: false)]
            }
            let records = fixture(24) + disabled + attention
                + fixture(5, health: "quota", prefix: "quota") + fixture(6, health: "dead", prefix: "dead")
            let groups = HistorySections(records).displayGroups()
            let collapsed: Set<HistorySections.Filter> = [.quota, .dead]
            var pagination = HistoryPagination()
            var page = pagination.page(in: groups, collapsed: collapsed)
            t.equal(page.visibleCount, 20)
            t.expect(page.hasMore, "未加载记录必须有加载入口")
            t.equal(page.groups.first?.id, .available, "可用组不会混入其他状态")
            pagination.reveal("disabled-3", in: groups, collapsed: collapsed)
            page = pagination.page(in: groups, collapsed: collapsed)
            t.expect(page.groups.flatMap(\.entries).contains { $0.id == "disabled-3" }, "旧记录位于后页也能先加载再定位")
            t.equal(page.groups.filter { $0.id == .quota || $0.id == .dead }.count, 2, "折叠组标题仍保留")
            t.expect(page.groups.filter { collapsed.contains($0.id) }.allSatisfy { $0.entries.isEmpty }, "折叠组不占渲染预算")
            t.equal(page.totalCount, 31, "折叠组不阻止其余可见记录分页")
            t.equal(page.groups.first(where: { $0.id == .attention })?.source.title, "部分通过 / 异常", "分页保留异常组标题")
            var expanded = collapsed; expanded.remove(.dead)
            pagination.reveal("dead-5", in: groups, collapsed: expanded)
            t.expect(pagination.page(in: groups, collapsed: expanded).groups.flatMap(\.entries).contains { $0.id == "dead-5" },
                     "展开后可定位失败分组的末页记录")
            let old = pagination.cursor
            pagination.reset()
            t.equal(pagination.cursor.limit, 20, "切换搜索或筛选恢复首批")
            t.expect(!pagination.loadNextPage(after: old, totalCount: 134), "切换查询后丢弃旧分页回调")
            let found = HistorySections(records, query: "disabled-3").displayGroups()
            t.equal(pagination.page(in: found).groups.flatMap(\.entries).map(\.id), ["disabled-3"], "搜索覆盖尚未加载的记录")
            let quota = HistorySections(records).displayGroups(for: .quota)
            t.equal(pagination.page(in: quota).visibleCount, 5, "专项筛选可直接加载原来折叠的分组")
            let before = pagination.cursor
            pagination.reveal("missing", in: groups)
            t.equal(pagination.cursor, before, "不存在的定位目标不扩充分页")
        }
        h.runSuite("HistoryPagination.collapsed partial group preserves paging and reveal") { t in
            var partial = fixture(3, prefix: "partial-collapse")
            for i in partial.indices {
                partial[i].models = ["fixture-model", "fixture-failed"]
                partial[i].modelProbeLog?["fixture-failed"] = [ProbePoint(t: 10, ms: nil, ok: false)]
            }
            let records = fixture(2) + partial + fixture(4, health: "reachable", prefix: "pending-collapse")
            let groups = HistorySections(records).displayGroups()
            let collapsed: Set<HistorySections.Filter> = [.attention]
            var pagination = HistoryPagination(pageSize: 2)
            let first = pagination.page(in: groups, collapsed: collapsed)
            t.equal(first.totalCount, 6, "折叠异常组的记录不占分页预算")
            t.expect(first.groups.first(where: { $0.id == .attention })?.entries.isEmpty == true,
                     "折叠后保留标题并隐藏组内记录")
            t.equal(first.groups.first(where: { $0.id == .attention })?.source.entries.count, 3,
                    "标题数量仍保留完整分组计数")
            pagination.reveal("pending-collapse-3", in: groups, collapsed: collapsed)
            t.equal(pagination.cursor.limit, 6, "定位下一组时跳过折叠异常组")
            let page = pagination.page(in: groups, collapsed: collapsed)
            t.expect(page.groups.flatMap(\.entries).contains { $0.id == "pending-collapse-3" }, "后续组末条记录可定位")
            t.expect(!page.groups.flatMap(\.entries).contains { $0.id.hasPrefix("partial-collapse") }, "定位其他组不会展开异常组")
            pagination.reveal("partial-collapse-2", in: groups)
            let expanded = pagination.page(in: groups)
            t.expect(expanded.groups.flatMap(\.entries).contains { $0.id == "partial-collapse-2" }, "展开后可定位异常组记录")
            t.equal(expanded.totalCount, 9, "展开后恢复完整计数")
        }
        h.runSuite("HistoryPagination.pinned status changes remain visible") { t in
            func available(_ id: String, _ ts: TimeInterval) -> HistoryEntry {
                var e = HistoryTests.entry(id, ts: ts)
                e.health = "ok"
                e.healthAt = ts
                return e
            }
            var records = (0..<12).map { available("status-\($0)", TimeInterval(20 - $0)) }
            var pagination = HistoryPagination(pageSize: 2)
            let before = HistorySections(records).displayGroups()
            t.equal(pagination.page(in: before).visibleCount, 2, "初始页面遵守分页预算")

            for index in 0..<3 {
                records[index].probeEnabled = false
                pagination.pin(records[index].id)
            }
            let after = HistorySections(records).displayGroups()
            let visible = pagination.page(in: after).groups.flatMap(\.entries)
            t.expect((0..<3).allSatisfy { index in visible.contains(where: { $0.id == records[index].id }) },
                     "连续停止三个 Provider 探测后仍都能在当前列表找到")
            t.expect(after.contains(where: { $0.id == .probeDisabled }), "仍保留已禁用探测分组")
            t.expect(pagination.page(in: after).visibleCount > pagination.pageSize,
                     "临时固定行优先于严格分页预算，避免用户刚操作就看不到记录")

            for index in 3..<12 { pagination.pin(records[index].id) }
            t.equal(pagination.pinnedIDs.count, HistoryPagination.maxPinnedCount,
                    "连续操作大量 Provider 时固定行数量有上限")
            t.expect(!pagination.pinnedIDs.contains(records[0].id),
                     "固定行上限淘汰最早操作，保留最近操作")

            pagination.reset()
            t.expect(pagination.pinnedIDs.isEmpty, "切换搜索/筛选时清理临时固定记录")
        }
        h.runSuite("HistoryPagination.boundaries and live data changes") { t in
            var pagination = HistoryPagination()
            let empty = pagination.page(in: [])
            t.expect(empty.groups.isEmpty && !empty.hasMore, "空列表无加载入口")
            t.expect(!pagination.loadNextPage(after: pagination.cursor, totalCount: 0), "空列表不加载")
            let groups = HistorySections(fixture(20)).displayGroups()
            t.expect(!pagination.page(in: groups).hasMore, "整页边界不生成空的下一页")
            let tail = HistorySections(fixture(21)).displayGroups()
            t.expect(pagination.loadNextPage(after: pagination.cursor, totalCount: 21), "尾页只加载剩余记录")
            t.equal(pagination.page(in: tail).visibleCount, 21)
            let afterDelete = HistorySections(fixture(3)).displayGroups()
            t.equal(pagination.page(in: afterDelete).visibleCount, 3, "删除后不保留旧行")
            t.expect(!pagination.page(in: afterDelete).hasMore, "删除后不显示空加载入口")
            pagination.reset()
            let newRecords = fixture(134)
            pagination.reveal("paged-133", in: HistorySections(newRecords).displayGroups())
            t.equal(pagination.page(in: HistorySections(newRecords).displayGroups()).visibleCount, 134, "最末页定位不漏记录")
            t.equal(HistoryPagination(pageSize: 0).pageSize, 1)
            t.equal(HistoryPagination(pageSize: -2).pageSize, 1)
        }
    }
}
