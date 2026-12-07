import Foundation

/// The final request gate is shared by availability, catalog, balance, protocol and authenticity probes.
/// Administrative configuration writes and normal client traffic do not use this gate.
enum ProviderProbePolicy {
    @TaskLocal static var permitsRequests = true
    @TaskLocal static var currentEntry: HistoryEntry?
    static let disabledMessage = "此 provider 已禁用探测；如需重测，请先开启「允许探测」"

    final class Ticket {
        let id = UUID()
        let request: URLRequest
        let entryID: String? = currentEntry?.id
        let cancel: () -> Void
        fileprivate var cancelled = false
        init(request: URLRequest, cancel: @escaping () -> Void) {
            self.request = request
            self.cancel = cancel
        }
    }

    private static let lock = NSLock()
    private static var active: [UUID: Ticket] = [:]

    private static func matches(_ entry: HistoryEntry, request: URLRequest) -> Bool {
        guard let endpoint = entry.url.flatMap(URL.init(string:)), let url = request.url,
              endpoint.host?.lowercased() == url.host?.lowercased(),
              (endpoint.port ?? (endpoint.scheme == "https" ? 443 : 80)) ==
                (url.port ?? (url.scheme == "https" ? 443 : 80)) else { return false }
        let bearer = request.value(forHTTPHeaderField: "Authorization")
        let key = request.value(forHTTPHeaderField: "x-api-key") ??
            bearer.flatMap { $0.lowercased().hasPrefix("bearer ") ? String($0.dropFirst(7)) : nil }
        guard let key else { return false }
        // Same account on the same endpoint remains protected across alternate API paths.
        return entry.credentialKeys.contains(key)
    }

    static func isAllowed(base: String, key: String) -> Bool {
        guard let url = URL(string: base) else { return false }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return allows(request)
    }

    private static func allows(_ request: URLRequest) -> Bool {
        let entries = HistoryStore.shared.snapshot()
        if let scope = currentEntry {
            guard let latest = entries.first(where: { $0.id == scope.id }),
                  latest.status == "active", latest.isProbeEnabled,
                  latest.probePolicyUpdatedAt == scope.probePolicyUpdatedAt else { return false }
        }
        return permitsRequests && !entries.contains(where: {
            $0.status == "active" && !$0.isProbeEnabled && matches($0, request: request)
        })
    }

    static func register(request: URLRequest, cancel: @escaping () -> Void) -> Ticket? {
        lock.lock(); defer { lock.unlock() }
        guard allows(request) else { return nil }
        let ticket = Ticket(request: request, cancel: cancel)
        active[ticket.id] = ticket
        return ticket
    }

    static func finish(_ ticket: Ticket) -> Bool {
        lock.lock(); defer { lock.unlock() }
        active.removeValue(forKey: ticket.id)
        return ticket.cancelled
    }

    static func cancelRequests(for entry: HistoryEntry) {
        lock.lock()
        let tickets = active.values.filter { $0.entryID == entry.id || matches(entry, request: $0.request) }
        for ticket in tickets { ticket.cancelled = true }
        lock.unlock()
        for ticket in tickets { ticket.cancel() }
    }
}
