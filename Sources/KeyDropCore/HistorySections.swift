import Foundation

/// 一份历史快照只排序一次；状态分组与可选筛选共用同一分类口径，组内最近导入在前。
public struct HistorySections {
    public enum Filter: String, CaseIterable {
        case all, available, attention, probeDisabled, unverified, quota, dead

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

        public var explanation: String {
            switch self {
            case .all:
                return "按当前配置的可用性实测结果分组；历史色块和真伪鉴定结果不决定分类。"
            case .available:
                return "当前配置已有通过证据，包含所选模型、凭据池及适用的 CPA 链路；经代理通过也归此类。"
            case .attention:
                return "部分模型或凭据通过，或存在 CPA 链路失败、同步异常、探测失败待复测；具体原因见每条记录。"
            case .probeDisabled:
                return "你已关闭此 Provider 的主动探测；配置和历史记录仍保留，可在客户端使用。"
            case .unverified:
                return "尚缺完整实测证据，仍可能可以使用；可点「可用性重测」。图片、音频、视频等需对应接口验证，DSH 专用配置需在 DSH 内验证。"
            case .quota:
                return "最近探测确认额度或余额耗尽，充值后可重新测试。"
            case .dead:
                return "最近探测失败或接口拒绝认证；可检查凭据、配置和网络后重试，不代表永久失效。"
            }
        }
    }

    public struct DisplayGroup: Identifiable {
        public let id: Filter
        public let entries: [HistoryEntry]
        public var title: String { id.title }
    }

    public func displayGroups(for filter: Filter = .all) -> [DisplayGroup] {
        let order: [Filter] = filter == .all
            ? Filter.allCases.filter { $0 != .all }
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
