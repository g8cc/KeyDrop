import Foundation

/// 同步 HTTP 数据任务的统一封装:锁保护的共享结果 + 超时后取消任务并回收回调。
///
/// 全项目原先有 ~10 处手写的 `semaphore + dataTask` 模式,普遍存在同一类缺陷:
///   1. `sem.wait` 超时后任务未 cancel,残留在后台跑完(白耗连接);
///   2. 超时后主线程读共享变量(status/body/data),后台回调稍后仍在写 —— 数据竞争;
///   3. 部分实现连 cancel 都没有(fetchSubscriptionProxies)。
/// 新增网络调用请一律走这里,不要重开手写模式。
enum NetSync {

    struct Outcome {
        let data: Data?
        let response: URLResponse?
        let error: Error?
        var probeBlocked = false
        /// 是否为等待超时后的强制取消(cancelled 或无响应都归入)
        var timedOut: Bool { error is URLError && (error as? URLError)?.code == .cancelled }
    }

    static func run(session: URLSession, request: URLRequest, timeout: TimeInterval, probe: Bool = false) -> Outcome {
        let operation = ImportOperation.current
        let cancelled = Outcome(data: nil, response: nil, error: URLError(.cancelled))
        if operation?.isCancelled == true { return cancelled }
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var data: Data?
        var response: URLResponse?
        var error: Error?

        let task = session.dataTask(with: request) { d, r, e in
            lock.lock()
            data = d; response = r; error = e
            lock.unlock()
            sem.signal()
        }
        let registration = operation?.register {
            task.cancel()
            sem.signal()
        }
        if operation != nil, registration == nil {
            task.cancel()
            return cancelled
        }
        defer { if let registration { operation?.unregister(registration) } }
        let ticket = probe ? ProviderProbePolicy.register(request: request) {
            task.cancel()
            sem.signal()
        } : nil
        if probe, ticket == nil {
            task.cancel()
            var blocked = cancelled
            blocked.probeBlocked = true
            return blocked
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            // cancel 后 URLSession 保证 completion 仍会被调用一次(带 cancelled error),
            // 这里同步等它到达,彻底关闭「回调悬空晚写」的窗口
            task.cancel()
            _ = sem.wait(timeout: .now() + 5)
        }
        if let ticket, ProviderProbePolicy.finish(ticket) {
            var blocked = cancelled
            blocked.probeBlocked = true
            return blocked
        }
        if operation?.isCancelled == true { return cancelled }
        lock.lock(); defer { lock.unlock() }
        return Outcome(data: data, response: response, error: error)
    }

    static func run(session: URLSession, url: URL, timeout: TimeInterval) -> Outcome {
        run(session: session, request: URLRequest(url: url), timeout: timeout)
    }

    static func statusCode(_ o: Outcome) -> Int {
        (o.response as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// 连接层「不可达」类错误:同一 host 的备用路径重试必然重复同一失败
    /// (DNS 拒绝/连接拒连/离线/TLS 失败),换 path 只是把同一超时再等一遍。
    /// 离线扫描单 key 曾最坏串行 13 个请求 ≈ 220s;短路后一个请求 ≈ 12s。
    /// timedOut 有意排除:读超时可能是单端点挂死,另一路径仍可能可用
    static func isUnreachable(_ o: Outcome) -> Bool {
        if o.probeBlocked { return true }
        guard let e = o.error as? URLError else { return false }
        switch e.code {
        case .cancelled: return ImportOperation.current?.isCancelled == true
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet,
             .internationalRoamingOff, .dataNotAllowed,
             .secureConnectionFailed, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            return true
        default:
            return false
        }
    }
}
