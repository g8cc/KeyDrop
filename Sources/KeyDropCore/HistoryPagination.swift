import Foundation

/// 只限制提交给列表的行数。搜索、状态分类和批量操作仍使用完整历史快照。
public struct HistoryPagination {
    public struct Cursor: Hashable {
        let generation: UUID
        public let limit: Int
    }

    public struct Group: Identifiable {
        public let source: HistorySections.DisplayGroup
        public let entries: [HistoryEntry]
        public var id: HistorySections.Filter { source.id }
    }

    public struct Page {
        public let groups: [Group]
        public let visibleCount: Int
        /// 折叠分组中的记录不占用加载预算；展开后再参与分页。
        public let totalCount: Int
        public var hasMore: Bool { visibleCount < totalCount }
    }

    public let pageSize: Int
    public private(set) var cursor: Cursor
    /// 最多保留最近操作的若干条记录，避免连续操作大量 Provider 后分页逐渐失去意义。
    public static let maxPinnedCount = 8
    /// 状态切换后临时固定的记录，避免它因跨分组分页而从当前视图消失。
    public private(set) var pinnedIDs: Set<String> = []
    private var pinnedOrder: [String] = []

    public init(pageSize: Int = 20) {
        self.pageSize = max(1, pageSize)
        cursor = Cursor(generation: UUID(), limit: max(1, pageSize))
    }

    public mutating func reset() {
        cursor = Cursor(generation: UUID(), limit: pageSize)
        pinnedIDs.removeAll()
        pinnedOrder.removeAll()
    }

    /// 保留用户刚操作的 Provider，即使状态变化使它跨到了当前分页之外。
    /// 只保留最近几条，确保连续操作不会把整份历史重新塞回首屏。
    public mutating func pin(_ id: String) {
        guard !id.isEmpty else { return }
        pinnedOrder.removeAll { $0 == id }
        pinnedOrder.append(id)
        pinnedIDs.insert(id)
        while pinnedOrder.count > Self.maxPinnedCount {
            let evicted = pinnedOrder.removeFirst()
            pinnedIDs.remove(evicted)
        }
    }

    public mutating func unpin(_ id: String) {
        pinnedIDs.remove(id)
        pinnedOrder.removeAll { $0 == id }
    }

    public func page(in groups: [HistorySections.DisplayGroup],
                     collapsed: Set<HistorySections.Filter> = []) -> Page {
        let total = groups.filter { $0.title == nil || !collapsed.contains($0.id) }
            .reduce(0) { $0 + $1.entries.count }
        var remaining = cursor.limit
        var displayed: [Group] = []
        var visible = 0
        for (index, group) in groups.enumerated() {
            let collapsedGroup = group.title != nil && collapsed.contains(group.id)
            if collapsedGroup {
                displayed.append(Group(source: group, entries: []))
                continue
            }

            // 正常记录继续遵守分页预算；刚被用户切换开关的记录作为 pinned
            // 例外补回，避免它从“可用”移到“已禁用探测”后落到当前页之外。
            let regular = remaining > 0 ? Array(group.entries.prefix(remaining)) : []
            let regularIDs = Set(regular.map(\.id))
            let pinned = group.entries.filter { pinnedIDs.contains($0.id) && !regularIDs.contains($0.id) }
            let entries = regular + pinned
            if !entries.isEmpty || group.title != nil {
                displayed.append(Group(source: group, entries: entries))
            }
            visible += entries.count
            remaining -= regular.count
            if regular.count < group.entries.count && remaining == 0 && pinned.isEmpty {
                let hasPinnedLater = groups.dropFirst(index + 1).contains { group in
                    group.entries.contains { pinnedIDs.contains($0.id) }
                }
                if !hasPinnedLater { break }
            }
        }
        return Page(groups: displayed, visibleCount: visible, totalCount: total)
    }

    /// 同一页的自动触发/手动点击最多生效一次；查询切换后的旧回调也不能追加新查询。
    @discardableResult
    public mutating func loadNextPage(after expected: Cursor, totalCount: Int) -> Bool {
        guard expected == cursor, cursor.limit < totalCount else { return false }
        let addition = min(pageSize, totalCount - cursor.limit)
        cursor = Cursor(generation: cursor.generation, limit: cursor.limit + addition)
        return true
    }

    /// 重复导入等定位操作必须先加载包含目标的整页，再交给 ScrollViewReader 定位。
    public mutating func reveal(_ id: String, in groups: [HistorySections.DisplayGroup],
                                collapsed: Set<HistorySections.Filter> = []) {
        var preceding = 0
        for group in groups where group.title == nil || !collapsed.contains(group.id) {
            if let offset = group.entries.firstIndex(where: { $0.id == id }) {
                let needed = preceding + offset + 1
                if needed > cursor.limit {
                    let extra = needed - cursor.limit
                    let remainder = extra % pageSize
                    let padding = remainder == 0 ? 0 : pageSize - remainder
                    let limit = needed > Int.max - padding ? needed : needed + padding
                    cursor = Cursor(generation: cursor.generation, limit: limit)
                }
                return
            }
            preceding += group.entries.count
        }
    }
}
