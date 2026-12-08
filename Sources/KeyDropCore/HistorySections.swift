import Foundation

/// 一份历史快照只排序一次；状态分组与可选筛选共用同一分类口径，组内最近导入在前。
public struct HistorySections {
    public enum Filter: String, CaseIterable {
        case all, available, attention, unverified, probeDisabled, quota, dead

        public var title: String {
            switch self {
            case .all: return "全部 Provider"
            case .available: return "已验证可用"
            case .attention: return "部分通过 / 异常"
            case .unverified: return "待验证"
            case .probeDisabled: return "已禁用探测"
            case .quota: return "额度耗尽"
            case .dead: return "探测失败"
            }
        }
    }

    public struct DisplayGroup: Identifiable {
        public let id: Filter
        public let entries: [HistoryEntry]
        // 仅移除「需关注」的分组标题；这些记录仍直接展示，不能悄悄丢弃或冒充全部可用。
        public var title: String? { id == .attention ? nil : id.title }
    }

    public func displayGroups(for filter: Filter = .all) -> [DisplayGroup] {
        let order: [Filter] = filter == .all
            ? [.available, .attention, .probeDisabled, .unverified, .quota, .dead]
            : [filter]
        let visibleIDs = filter == .all ? Set(all.map(\.id)) : nil
        return order.compactMap { category in
            let entries = rows(for: category).filter { visibleIDs?.contains($0.id) ?? true }
            return entries.isEmpty ? nil : DisplayGroup(id: category, entries: entries)
        }
    }

    public private(set) var all: [HistoryEntry] = []
    public private(set) var totalCount = 0
    public private(set) var probeDisabled: [HistoryEntry] = []
    public private(set) var available: [HistoryEntry] = []
    public private(set) var attention: [HistoryEntry] = []
    public private(set) var unverified: [HistoryEntry] = []
    public private(set) var quota: [HistoryEntry] = []
    public private(set) var dead: [HistoryEntry] = []
    public private(set) var okCount = 0
    public private(set) var warnCount = 0

    public func rows(for filter: Filter) -> [HistoryEntry] {
        switch filter {
        case .all: return all
        case .available: return available
        case .attention: return attention
        case .unverified: return unverified
        case .probeDisabled: return probeDisabled
        case .quota: return quota
        case .dead: return dead
        }
    }

    public init(_ entries: [HistoryEntry], query: String = "", limit: Int = .max) {
        let terms = query.lowercased().split(whereSeparator: { $0.isWhitespace })
        let limit = max(0, limit)
        for e in entries.filter({ $0.status == "active" }).sorted(by: { $0.ts == $1.ts ? $0.id < $1.id : $0.ts > $1.ts }) {
            totalCount += 1
            let availability = e.availability
            if availability == .chainError || availability == .partial || availability == .retry || availability == .syncError || availability == .poolPartial {
                warnCount += 1
            } else if availability == .available || availability == .proxyAvailable {
                okCount += 1
            }
            if !terms.isEmpty {
                let haystack = ([e.id, e.name, e.url, e.keyMasked, e.model] + (e.models ?? []) + e.tags)
                    .compactMap { $0 }.joined(separator: " ").lowercased()
                guard terms.allSatisfy({ haystack.contains($0) }) else { continue }
            }
            if all.count < limit { all.append(e) }
            switch availability {
            case .probeDisabled:
                if probeDisabled.count < limit { probeDisabled.append(e) }
            case .dead, .error:
                if dead.count < limit { dead.append(e) }
            case .quota:
                if quota.count < limit { quota.append(e) }
            case .available, .proxyAvailable:
                if available.count < limit { available.append(e) }
            case .partial, .chainError, .retry, .syncError, .poolPartial:
                if attention.count < limit { attention.append(e) }
            case .unverified, .reachable, .dshOnly, .chainUnverified:
                if unverified.count < limit { unverified.append(e) }
            case .inactive: break
            }
        }
    }
}
