import Foundation
import KeyDropCore

/// 极简 HTTP 服务:固定 200 JSON 响应 / 或 404;支持作为 HTTP 代理转发
final class MockHTTPServer {
    private let listener: TCPServer
    let importProbeStarted = DispatchSemaphore(value: 0)
    let releaseImportProbe = DispatchSemaphore(value: 0)
    var port: Int { listener.port }

    enum Mode {
        case stalledImportProbe
        case nativeAnthropic, nativeLimited, nativeInvalid, nativeBadModel, nativeMultiple, nativeRetry, emptyChat, errorChat
        case catalogOnly
        case openAI    // 200 {"data":[{id}]}
        case notFound  // 404 空
        case disconnectedCatalog // 无 HTTP 响应的网络层失败
        case gateway404 // GET 全 404;POST /chat/completions → 404 + JSON error(网关可达,模型校验)
        case balanceOK    // /models 200 + /auth/key limit>usage(有余额)
        case balanceZero  // /models 200 + /auth/key usage>=limit(无余额)
        case balanceNoInfo // /models 200,余额接口 404
        case html200     // /models → 200 HTML 兜底页(假阳性);/v1/models → 401
        case quota429    // /models → 200;POST chat → 429 quota exhausted
        case chat401     // /models → 200(公共端点);POST chat → 401(认证失败/key 失效)
        case chat524     // /models → 200;POST chat → 424 服务不可用
        case manyModels  // /models → 200,8 个模型(触发 >5 选择器路径)
        case chatOK      // /models → 200 空列表;POST chat → 200(网关无模型列表但 chat 可用)
        case claudeModels // /models → 200,纯 claude 系(测 codex→claude 反向迁移)
        case nonChatModels // /models → 200,图生在前 + chat 家族在后(测激活模型不落图生)
        case modalityCatalog, specializedCatalog // mixed or media-only catalogs; record which IDs were sent to chat
        case dottedModels // /models → 200,7 个 stepfun 式模型(5 个含点、会被 looksLikeModel 域名规则误杀)
        case selectiveAuth // Authorization 含 invalid 的 key 返回 401,其余正常
        case selectiveModelQuota // /models 返回 4 模型(1 个 *-free + 3 限流);chat 仅 free 模型 200,其余 429 quota
        case partialCatalog, modelPermissions
        case billingCentsOK    // /auth/key 404;new-api billing:hard_limit_usd=100($),total_usage=500(美分=$5)→ 有余额
        case billingCentsSpent // 同上但 total_usage=10000(美分=$100)→ 用尽
        case html200All        // 任意路径 200 + HTML 兜底页(SPA),chat 也不例外
        case regionBlock403    // 任意路径 → 403 + JSON「access from your region is not available」(地域封锁,非 key 失效)
        case clientPolicy403, clientPolicyCodex, clientPolicyCodexGatewayOnly, clientPolicyCodexQuota, clientPolicyCodexDegraded, clientPolicyCodexAuth, clientPolicyCodexMixed, unrelatedCLIAuth401 // 正向客户端策略拒绝 / Codex 兼容回退 / 仅网关可达 / 反向误判保护
        case cpaMgmt  // CPA 管理 API:config.yaml GET/PUT + auth-files 列表/下载/字段 PATCH(真实事故 v1.4.13)
        case webdav   // WebDAV:PUT 存/GET 取/MKCOL(账本同步回环测试)
        case magpie   // Magpie Web API:?k= 登录换 Cookie + providers 增删改
    }
    // cpaMgmt 状态:跨线程访问,统一走锁
    let mgmtLock = NSLock()
    private var requestCounts: [String: Int] = [:]
    private var observedChatModels: [String] = []
    func chatModelsRequested() -> [String] {
        mgmtLock.lock(); defer { mgmtLock.unlock() }
        return observedChatModels
    }
    func countRequests(_ path: String) -> Int {
        mgmtLock.lock(); defer { mgmtLock.unlock() }
        return requestCounts[path] ?? 0
    }
    var totalRequestCount: Int {
        mgmtLock.lock(); defer { mgmtLock.unlock() }
        return requestCounts.values.reduce(0, +)
    }
    var cpaYAML = "# cpa-mgmt-sentinel\nport: 8317\n"
    var cpaPutBody = ""
    var cpaPatchBody = ""
    var cpaPatchName = ""
    var cpaAuthHeader = ""
    var davStore: [String: Data] = [:]
    // magpie mock 状态:登录后发 Cookie;providers 内存存储
    var magpieProviders: [[String: Any]] = []
    var magpieSaveCount = 0
    var magpieDeleteCount = 0
    var magpieLoginCount = 0
    var magpieSeen: [String] = []
    var magpieExpectedKey: String? = nil
    var magpieFailSave = false
    var magpieAfterSave: (() -> Void)? = nil
    // Consume these failures only after the next successful save, so tests can
    // reproduce a committed write followed by a failed verification/compensation read.
    var magpieFailProviderListsAfterSave = 0
    private var magpieProviderListsToFail = 0
    var magpieIgnoreSave = false
    var magpieIgnoreDelete = false
    var magpiePublicShape = false
    var davPushCount = 0
    var davRevision = 0
    var cpaAuthFiles: [String: String] = [
        "acc-a.json": "{\"type\":\"xai\",\"email\":\"a@x.com\",\"proxy_url\":\"\"}"
    ]
    let mode: Mode
    private let chatResponse: String?
    private let catalogResponses: [String: String]

    init(mode: Mode = .openAI, proxy: Bool = false, chatResponse: String? = nil, catalogResponses: [String: String] = [:]) throws {
        self.mode = mode
        self.chatResponse = chatResponse
        self.catalogResponses = catalogResponses
        listener = try TCPServer()
        Thread.detachNewThread { [weak self] in
            self?.serveLoop()
        }
    }

    private func serveLoop() {
        while true {
            guard let client = listener.accept() else { break }
            Thread.detachNewThread { [weak self] in
                self?.handle(client)
            }
        }
    }

    private func handle(_ client: SocketClient) {
        guard var req = client.readRequest() else { return }
        let headerOnly = req
        let line = headerOnly.components(separatedBy: "\r\n").first ?? ""
        let parts = line.components(separatedBy: " ")
        guard parts.count >= 2 else { return }
        let method = parts[0]
        let target = parts[1]
        mgmtLock.lock()
        requestCounts[target, default: 0] += 1
        mgmtLock.unlock()
        if mode == .disconnectedCatalog {
            client.close()
            return
        }
        if method == "GET", let response = catalogResponses[target] {
            respond(client, 200, "OK", response)
            return
        }
        if method == "POST", let chatResponse {
            respond(client, 200, "OK", chatResponse)
            return
        }
        if mode == .stalledImportProbe {
            if target == "/v1/models" {
                respond(client, 200, "OK", #"{"data":[{"id":"deepseek-test"}]}"#)
            } else {
                importProbeStarted.signal()
                _ = releaseImportProbe.wait(timeout: .now() + 8)
                respond(client, 200, "OK", #"{"choices":[{"message":{"role":"assistant","content":"ok"}}]}"#)
            }
            return
        }
        if mode == .emptyChat || mode == .errorChat {
            respond(client, 200, "OK", mode == .emptyChat ? "" : #"{"error":{"message":"upstream failed"}}"#)
            return
        }
        // 仅 selectiveModelQuota 的 chat POST 需要 body 里的 model 字段来区分响应。
        // 其它模式一律不读 body → 行为与旧 mock 完全一致,不会因等待 body 而死锁。
        // readUntil 收满 \r\n\r\n 即返回,但 URLSession 常把 header+body 一并送达,
        // 所以先判断分隔符之后是否已有 >= content-length 的字节,已有就不再 recv
        // (否则 readBody 会对着已发完的流死等满 SO_RCVTIMEO,4 模型 × 3s 拖死测试)。
        if [.nativeAnthropic, .nativeLimited, .nativeInvalid, .nativeBadModel, .nativeMultiple, .nativeRetry].contains(mode) {
            if method == "GET", target.hasSuffix("/models") {
                respond(client, 200, "OK", mode == .nativeMultiple ? #"{"data":[{"id":"claude-sonnet-4-6"},{"id":"claude-opus-4-6"},{"id":"claude-haiku-4-5"}]}"# : #"{"data":[{"id":"claude-sonnet-4-6"}]}"#)
            } else if method == "POST", target.hasSuffix("/messages") {
                if mode == .nativeInvalid || !req.lowercased().contains("x-api-key: sk-native") || !req.lowercased().contains("anthropic-version: 2023-06-01") {
                    respond(client, 401, "Unauthorized", #"{"type":"error","error":{"type":"authentication_error"}}"#)
                } else if mode == .nativeRetry {
                    let body = #"{"error":{"type":"rate_limit_error"}}"#
                    client.write("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
                    client.close()
                } else if mode == .nativeLimited {
                    respond(client, 429, "Too Many Requests", #"{"type":"error","error":{"type":"rate_limit_error","message":"AWS queue busy"}}"#)
                } else if mode == .nativeBadModel {
                    respond(client, 400, "Bad Request", #"{"type":"error","error":{"type":"invalid_request_error","message":"unsupported model"}}"#)
                } else {
                    respond(client, 200, "OK", #"{"type":"message","role":"assistant","content":[{"type":"text","text":"ok"}]}"#)
                }
            } else {
                respond(client, 404, "Not Found", #"{"error":{"message":"route not found"}}"#)
            }
            return
        }
        if mode == .cpaMgmt {
            handleCPAMgmt(client, req, method, target)
            return
        }
        if mode == .webdav {
            handleWebDAV(client, req, method, target)
            return
        }
        if mode == .magpie {
            handleMagpie(client, req, method, target)
            return
        }
        if [.selectiveModelQuota, .partialCatalog, .modelPermissions, .modalityCatalog, .specializedCatalog].contains(mode), method == "POST", target.contains("/chat/completions"),
           let r = headerOnly.lowercased().range(of: "content-length:"),
           let n = Int(headerOnly.lowercased()[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(while: { $0.isNumber })), n > 0 {
            var bodySoFar = ""
            if let sep = headerOnly.range(of: "\r\n\r\n") {
                bodySoFar = String(headerOnly[sep.upperBound...])
            }
            let have = bodySoFar.utf8.count
            req = have >= n ? headerOnly : headerOnly + client.readBody(toLength: n - have)
        }
        let authorization = req.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("authorization:") } ?? ""
        let apiKey = req.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("x-api-key:") } ?? ""
        // Both OpenAI and Anthropic probes carry the same credential in
        // different headers; selectiveAuth must model invalid credentials for
        // either protocol so a fallback probe cannot mask a 401.
        let invalidKey = authorization.contains("invalid") || apiKey.contains("invalid")
        let codexIdentity = req.lowercased().contains("originator: codex_cli_rs")
            && req.lowercased().contains("user-agent: codex-cli")
        // POST body 里的 model 字段(selectiveModelQuota 按模型区分响应):
        // JSON 形如 "model":"xxx",用捕获组直接取引号内值
        var requestedModel = ""
        if let re = try? NSRegularExpression(pattern: "\"model\"\\s*:\\s*\"([^\"]*)\""),
           let m = re.firstMatch(in: req, range: NSRange(req.startIndex..., in: req)), m.numberOfRanges >= 2,
           let gr = Range(m.range(at: 1), in: req) {
            requestedModel = String(req[gr]).replacingOccurrences(of: "\\/", with: "/")
        }

        if [.modalityCatalog, .specializedCatalog].contains(mode), method == "POST", target.contains("/chat/completions") {
            mgmtLock.lock()
            observedChatModels.append(requestedModel)
            mgmtLock.unlock()
        }

        if mode == .modelPermissions {
            if method == "GET", target.hasSuffix("/models") {
                respond(client, 200, "OK", #"{"data":[{"id":"denied-model"},{"id":"available-model"}]}"#)
            } else if method == "POST", target.contains("/chat/completions"), requestedModel == "available-model" {
                respond(client, 200, "OK", #"{"choices":[{"message":{"content":"ok"}}]}"#)
            } else {
                respond(client, 403, "Forbidden", #"{"error":{"message":"This model is not allowed for this API key"}}"#)
            }
            return
        }

        if method == "GET" && target.hasPrefix("http://") {
            // HTTP 代理模式:绝对 URI,转发到目标
            if let url = URL(string: target), let host = url.host {
                let port = url.port ?? (url.scheme == "https" ? 443 : 80)
                let upstream = "\(host):\(port)"
                let path = url.path.isEmpty ? "/" : url.path
                let fwd = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n"
                if let sock = TCPServer.connect(host: upstream) {
                    sock.write(fwd)
                    let resp = sock.readResponse()
                    client.write(resp)
                    sock.close()
                } else {
                    client.write("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
                }
            } else {
                client.write("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
            }
            client.close()
            return
        }

        var body = ""
        if [.modalityCatalog, .specializedCatalog].contains(mode) {
            if method == "GET", target.hasSuffix("/models") {
                let media = ["Xing-Video2.1", "xing-audio3.0", "xing-image2.0", "stepaudio-2.5-tts"]
                let ids = mode == .specializedCatalog ? media : ["xing4.1-preview", "xing-vl2.0"] + media
                body = "{\"data\":[" + ids.map { "{\"id\":\"\($0)\",\"object\":\"model\"}" }.joined(separator: ",") + "]}"
            } else if method == "POST", target.contains("/chat/completions") {
                body = #"{"choices":[{"message":{"role":"assistant","content":"ok"}}]}"#
            }
        } else if mode == .selectiveModelQuota {
            if method == "GET", target.hasSuffix("/models") {
                // 4 个模型:仅 z-ai/glm-5.3-free 可用,composer/grok-4.5/grok-4.6 按模型限流
                body = "{\"data\":[" + [
                    "{\"id\":\"composer-2.5\",\"object\":\"model\"}",
                    "{\"id\":\"grok-4.5\",\"object\":\"model\"}",
                    "{\"id\":\"grok-4.6\",\"object\":\"model\"}",
                    "{\"id\":\"z-ai/glm-5.3-free\",\"object\":\"model\"}"
                ].joined(separator: ",") + "]}"
            } else if target.contains("/chat/completions") {
                if requestedModel.contains("free") {
                    body = "{\"id\":\"c\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}"
                } else {
                    body = "{\"error\":{\"code\":\"429\",\"message\":\"quota exhausted\"}}"
                }
            }
        } else if mode == .partialCatalog {
            if target.hasSuffix("/models") {
                body = "{\"data\":[{\"id\":\"other-model\",\"object\":\"model\"}]}"
            } else if target.contains("/chat/completions") {
                if requestedModel == "z-ai/glm-5.3" {
                    body = "{\"id\":\"chatcmpl-1\",\"object\":\"chat.completion\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}"
                } else {
                    body = "{\"error\":{\"code\":\"424\",\"message\":\"model unavailable\"}}"
                }
            }
        } else if mode == .selectiveAuth && invalidKey {
            body = "{\"error\":{\"message\":\"Unauthorized\"}}"
        } else if mode == .selectiveAuth {
            body = "{\"data\":[{\"id\":\"grok-4.6\",\"object\":\"model\"}]}"
        } else if mode == .openAI || mode == .catalogOnly {
            body = "{\"data\":[{\"id\":\"gpt-5.6-sol\",\"object\":\"model\"},{\"id\":\"glm-5.2\",\"object\":\"model\"}]}"
        } else if mode == .gateway404, method == "POST" {
            body = "{\"error\":{\"code\":\"UnsupportedModel\",\"message\":\"model does not support the agent plan feature\"}}"
        } else if mode == .balanceOK {
            if target.hasSuffix("/auth/key") {
                body = "{\"data\":{\"label\":\"t\",\"limit\":10,\"usage\":2}}"
            } else {
                body = "{\"data\":[{\"id\":\"gpt-5.6-sol\",\"object\":\"model\"}]}"
            }
        } else if mode == .balanceZero {
            if target.hasSuffix("/auth/key") {
                body = "{\"data\":{\"label\":\"t\",\"limit\":5,\"usage\":5}}"
            } else {
                body = "{\"data\":[{\"id\":\"gpt-5.6-sol\",\"object\":\"model\"}]}"
            }
        } else if mode == .billingCentsOK || mode == .billingCentsSpent {
            if target.hasSuffix("/dashboard/billing/subscription") {
                body = "{\"object\":\"billing_subscription\",\"hard_limit_usd\":100}"
            } else if target.hasSuffix("/dashboard/billing/usage") {
                body = "{\"object\":\"list\",\"total_usage\":\(mode == .billingCentsOK ? 500 : 10000)}"
            }
        } else if mode == .html200All {
            body = "<!doctype html><html><body>app</body></html>"
        } else if mode == .regionBlock403 {
            body = "{\"error\":{\"message\":\"API access from your region is not available. Token Harbor cannot serve requests from regions under US sanctions or export controls.\"}}"
        } else if mode == .clientPolicy403 {
            body = "{\"error\":{\"message\":\"Only Codex CLI requests are permitted for this provider.\"}}"
        } else if mode == .clientPolicyCodex {
            if codexIdentity, method == "GET", target.hasSuffix("/models") {
                body = "{\"data\":[{\"id\":\"gpt-codex-compatible\",\"object\":\"model\"}]}"
            } else if codexIdentity, method == "POST", target.contains("/chat/completions") {
                body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}"
            } else {
                body = "{\"error\":{\"message\":\"Only Codex CLI requests are permitted for this provider.\"}}"
            }
        } else if mode == .clientPolicyCodexQuota || mode == .clientPolicyCodexDegraded || mode == .clientPolicyCodexAuth || mode == .clientPolicyCodexMixed {
            if codexIdentity, method == "GET", target.hasSuffix("/models") {
                body = "{\"data\":[{\"id\":\"gpt-codex-compatible\",\"object\":\"model\"}]}"
            } else if method == "POST", target.contains("/chat/completions"), mode == .clientPolicyCodexMixed {
                body = codexIdentity
                    ? "{\"error\":{\"message\":\"invalid API key\"}}"
                    : "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}"
            } else if codexIdentity, method == "POST" {
                if mode == .clientPolicyCodexQuota {
                    body = "{\"error\":{\"message\":\"quota exhausted\"}}"
                } else if mode == .clientPolicyCodexAuth {
                    body = "{\"error\":{\"message\":\"invalid API key\"}}"
                } else {
                    body = "{\"error\":{\"message\":\"upstream unavailable\"}}"
                }
            } else {
                body = "{\"error\":{\"message\":\"Only Codex CLI requests are permitted for this provider.\"}}"
            }
        } else if mode == .clientPolicyCodexGatewayOnly {
            if codexIdentity, method == "POST", target.contains("/chat/completions") {
                body = "{\"error\":{\"message\":\"unsupported model\"}}"
            } else if codexIdentity, method == "GET", target.hasSuffix("/models") {
                body = "{\"error\":{\"message\":\"not found\"}}"
            } else {
                body = "{\"error\":{\"message\":\"Only Codex CLI requests are permitted for this provider.\"}}"
            }
        } else if mode == .unrelatedCLIAuth401 {
            body = "{\"error\":{\"message\":\"Unauthorized: only clients with valid API keys can use this endpoint. The CLI SDK guide is available here.\"}}"
        } else if mode == .balanceNoInfo {
            body = "{\"data\":[{\"id\":\"gpt-5.6-sol\",\"object\":\"model\"}]}"
        } else if mode == .html200 {
            if target.hasSuffix("/models") && !target.hasSuffix("/v1/models") {
                body = "<!doctype html><html><body>app</body></html>"
            } else if target.hasSuffix("/v1/models") {
                body = "{\"error\":{\"message\":\"Invalid token\"}}"
            }
        } else if mode == .quota429 {
            if target.hasSuffix("/models") {
                body = "{\"data\":[{\"id\":\"mimo-v2.5-pro\",\"object\":\"model\"}]}"
            } else if target.contains("/chat/completions") {
                body = "{\"error\":{\"code\":\"429\",\"message\":\"quota exhausted\",\"type\":\"limitation\"}}"
            }
        } else if mode == .chat401 {
            if target.hasSuffix("/models") {
                body = "{\"data\":[{\"id\":\"gpt-5.6-sol\",\"object\":\"model\"}]}"
            } else if target.contains("/chat/completions") {
                body = "{\"error\":{\"message\":\"Unauthorized\",\"type\":\"api_error\"}}"
            }
        } else if mode == .chat524 {
            if target.hasSuffix("/models") {
                body = "{\"data\":[{\"id\":\"gpt-5.6-sol\",\"object\":\"model\"}]}"
            } else if target.contains("/chat/completions") || target.contains("/responses") {
                body = "{\"error\":{\"message\":\"Service temporarily unavailable\",\"type\":\"api_error\"}}"
            }
        } else if mode == .manyModels {
            if target.hasSuffix("/models") {
                let items = (1...8).map { n in "{\"id\":\"model-\(n)-sample\",\"object\":\"model\"}" }
                body = "{\"data\":[" + items.joined(separator: ",") + "]}"
            }
        } else if mode == .chatOK {
            if target.hasSuffix("/models") {
                body = "{\"data\":[]}"
            } else if target.contains("/chat/completions") {
                body = "{\"id\":\"chatcmpl-1\",\"object\":\"chat.completion\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}"
            }
        } else if mode == .claudeModels {
            body = "{\"data\":[{\"id\":\"claude-sonnet-4-5\",\"object\":\"model\"},{\"id\":\"claude-opus-4-1\",\"object\":\"model\"}]}"
        } else if mode == .nonChatModels {
            body = "{\"data\":[{\"id\":\"dall-e-3\",\"object\":\"model\"},{\"id\":\"deepseek-v4-flash-0731\",\"object\":\"model\"}]}"
        } else if mode == .dottedModels {
            if target.hasSuffix("/models") {
                // 复刻 stepfun step_plan 真实返回:非白名单家族(step-*)+点分命名的
                // 新版模型名,旧的 looksLikeModel 过滤会把 5 个点分名当域名误杀
                let ids = ["step-3.7-flash", "stepaudio-2.5-tts", "stepaudio-2.5-asr",
                           "step-image-edit-2", "step-3.5-flash-2603", "step-3.5-flash", "step-5-preview"]
                body = "{\"data\":[" + ids.map { "{\"id\":\"\($0)\",\"object\":\"model\"}" }.joined(separator: ",") + "]}"
            } else if target.contains("/chat/completions") {
                body = "{\"id\":\"chatcmpl-1\",\"object\":\"chat.completion\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}"
            }
        }
        // These mocks serve a real chat shape when simulating a usable gateway.
        if method == "POST", target.contains("/chat/completions"),
           [Mode.openAI, .balanceOK, .balanceZero, .balanceNoInfo, .manyModels, .claudeModels, .nonChatModels].contains(mode)
            || (mode == .selectiveAuth && !invalidKey) {
            body = #"{"choices":[{"message":{"role":"assistant","content":"ok"}}]}"#
        }
        let status: String
        if mode == .selectiveModelQuota, target.contains("/chat/completions"), !requestedModel.contains("free") {
            status = "429 Too Many Requests"
        } else if mode == .selectiveAuth && invalidKey {
            status = "401 Unauthorized"
        } else if mode == .html200 && target.hasSuffix("/v1/models") {
            status = "401 Unauthorized"
        } else if mode == .quota429 && target.contains("/chat/completions") {
            status = "429 Too Many Requests"
        } else if mode == .chat401 && target.contains("/chat/completions") {
            status = "401 Unauthorized"
        } else if mode == .chat524 && (target.contains("/chat/completions") || target.contains("/responses")) {
            status = "424 Failed Dependency"
        } else if mode == .partialCatalog && target.contains("/chat/completions") {
            status = requestedModel == "z-ai/glm-5.3" ? "200 OK" : "424 Failed Dependency"
        } else if (mode == .billingCentsOK || mode == .billingCentsSpent) && target.contains("/dashboard/billing/") {
            status = "200 OK"
        } else if mode == .html200All {
            status = "200 OK"
        } else if mode == .regionBlock403 {
            status = "403 Forbidden"
        } else if mode == .clientPolicy403 {
            status = "403 Forbidden"
        } else if mode == .clientPolicyCodex {
            status = codexIdentity ? "200 OK" : "403 Forbidden"
        } else if mode == .clientPolicyCodexQuota || mode == .clientPolicyCodexDegraded || mode == .clientPolicyCodexAuth || mode == .clientPolicyCodexMixed {
            if codexIdentity, method == "GET", target.hasSuffix("/models") {
                status = "200 OK"
            } else if method == "POST", target.contains("/chat/completions"), mode == .clientPolicyCodexMixed {
                status = codexIdentity ? "401 Unauthorized" : "200 OK"
            } else if codexIdentity, method == "POST" {
                status = mode == .clientPolicyCodexQuota ? "429 Too Many Requests"
                    : (mode == .clientPolicyCodexAuth ? "401 Unauthorized" : "503 Service Unavailable")
            } else {
                status = "403 Forbidden"
            }
        } else if mode == .clientPolicyCodexGatewayOnly {
            if codexIdentity, method == "POST", target.contains("/chat/completions") {
                status = "400 Bad Request"
            } else if codexIdentity, method == "GET", target.hasSuffix("/models") {
                status = "404 Not Found"
            } else {
                status = "403 Forbidden"
            }
        } else if mode == .unrelatedCLIAuth401 {
            status = "401 Unauthorized"
        } else if mode == .openAI || mode == .catalogOnly || mode == .balanceOK || mode == .balanceZero || mode == .balanceNoInfo || mode == .quota429 || mode == .chat401 || mode == .manyModels || mode == .chatOK || mode == .claudeModels || mode == .nonChatModels || mode == .modalityCatalog || mode == .specializedCatalog || mode == .dottedModels || mode == .selectiveAuth || mode == .selectiveModelQuota || mode == .partialCatalog && target.hasSuffix("/models") || (mode == .chat524 && target.hasSuffix("/models")) {
            status = "200 OK"
        } else {
            status = "404 Not Found"
        }
        let resp = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        client.write(resp)
        client.close()
    }

    // MARK: - CPA 管理 API mock

    private func respond(_ client: SocketClient, _ code: Int, _ reason: String, _ body: String, contentType: String = "application/json") {
        let resp = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        client.write(resp)
        client.close()
    }

    private func handleMagpie(_ client: SocketClient, _ req: String, _ method: String, _ target: String) {
        mgmtLock.lock()
        defer { mgmtLock.unlock() }
        magpieSeen.append(req.components(separatedBy: "\r\n").first ?? "?")
        let hasCookie = req.lowercased().contains("cookie: magpie=test")
        // 登录:GET /?k=... 换 Cookie
        if method == "GET", target.contains("/?k=") || target.hasPrefix("/?k=") {
            magpieLoginCount += 1
            let key = URLComponents(string: "http://localhost" + target)?.queryItems?.first { $0.name == "k" }?.value
            if let expected = magpieExpectedKey, key != expected {
                respond(client, 401, "Unauthorized", "{}"); return
            }
            client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nSet-Cookie: magpie=test; Path=/\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
            client.close()
            return
        }
        guard hasCookie else {
            respond(client, 401, "Unauthorized", "{\"error\":\"no cookie\"}")
            return
        }
        var body: [String: Any] = [:]
        if let sep = req.range(of: "\r\n\r\n"),
           let obj = try? JSONSerialization.jsonObject(with: Data(req[sep.upperBound...].utf8)) as? [String: Any] {
            body = obj
        } else if let r = req.lowercased().range(of: "content-length:"),
                  let n = Int(req.lowercased()[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                      .prefix(while: { $0.isNumber })), n > 0 {
            let text = client.readBody(toLength: n)
            body = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
        }
        if target.hasPrefix("/api/providers") {
            if magpieProviderListsToFail > 0 {
                magpieProviderListsToFail -= 1
                respond(client, 502, "Bad Gateway", "{}")
                return
            }
            let payload = "{\"providers\":" + magpieJSON(magpieProviders) + "}"
            respond(client, 200, "OK", payload, contentType: "application/json")
            return
        }
        if target == "/api/provider/key", method == "POST" {
            guard let id = body["id"] as? String,
                  let provider = magpieProviders.first(where: { $0["id"] as? String == id }),
                  let key = provider["key"] as? String,
                  let data = try? JSONSerialization.data(withJSONObject: ["key": key]),
                  let payload = String(data: data, encoding: .utf8) else {
                respond(client, 404, "Not Found", "{}"); return
            }
            respond(client, 200, "OK", payload, contentType: "application/json")
            return
        }
        if target == "/api/provider/save" {
            magpieSaveCount += 1
            if magpieFailSave { respond(client, 503, "Unavailable", "{}"); return }
            if body["balanceToken"] is [String: Any] || body["key"] is [String: Any] {
                respond(client, 400, "Bad Request", "{}"); return
            }
            if magpieIgnoreSave { respond(client, 200, "OK", "{}"); return }
            if let id = body["id"] as? String {
                magpieProviders.removeAll { ($0["id"] as? String) == id }
                magpieProviders.append(body)
                magpieAfterSave?()
            }
            magpieProviderListsToFail = max(0, magpieFailProviderListsAfterSave)
            magpieFailProviderListsAfterSave = 0
            let payload = "{\"providers\":" + magpieJSON(magpieProviders) + "}"
            respond(client, 200, "OK", payload, contentType: "application/json")
            return
        }
        if target == "/api/provider/delete" {
            magpieDeleteCount += 1
            if !magpieIgnoreDelete, let id = body["id"] as? String {
                magpieProviders.removeAll { ($0["id"] as? String) == id }
            }
            let payload = "{\"providers\":" + magpieJSON(magpieProviders) + "}"
            respond(client, 200, "OK", payload, contentType: "application/json")
            return
        }
        respond(client, 404, "Not Found", "")
    }

    private func magpieJSON(_ providers: [[String: Any]]) -> String {
        let rows = providers.map { provider -> [String: Any] in
            guard magpiePublicShape else { return provider }
            var p = provider
            let models = p["models"] as? [String] ?? []
            p["chosen"] = models
            p["models"] = models.map { ["id": $0, "chosen": true] as [String: Any] }
            p["key"] = ["set": true, "masked": "sk-…"] as [String: Any]
            p["balanceToken"] = ["takes": false, "set": false]
            return p
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    private func handleWebDAV(_ client: SocketClient, _ req: String, _ method: String, _ target: String) {
        mgmtLock.lock()
        defer { mgmtLock.unlock() }
        var body = Data()
        if method == "PUT" {
            if let sep = req.range(of: "\r\n\r\n") {
                body = Data(req[sep.upperBound...].utf8)
            }
            if let r = req.lowercased().range(of: "content-length:"),
               let n = Int(req.lowercased()[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                   .prefix(while: { $0.isNumber })), n > 0, body.count < n {
                body.append(client.readBody(toLength: n - body.count).data(using: .utf8) ?? Data())
            }
        }
        let tag = "\"revision-\(davRevision)\""
        func reply(_ status: String, data: String = "") {
            client.write("HTTP/1.1 \(status)\r\nETag: \"revision-\(davRevision)\"\r\nContent-Type: application/octet-stream\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n\(data)")
            client.close()
        }
        switch method {
        case "PUT":
            let headers = req.components(separatedBy: "\r\n").map { $0.lowercased() }
            if (davStore[target] != nil && headers.contains("if-none-match: *")) ||
                (headers.contains { $0.hasPrefix("if-match:") } &&
                    (davStore[target] == nil || !headers.contains("if-match: " + tag))) {
                respond(client, 412, "Precondition Failed", "")
                return
            }
            davStore[target] = body
            davPushCount += 1
            davRevision += 1
            reply("201 Created")
        case "GET":
            if let data = davStore[target], let text = String(data: data, encoding: .utf8) {
                reply("200 OK", data: text)
            } else {
                respond(client, 404, "Not Found", "")
            }
        case "MKCOL":
            respond(client, 201, "Created", "")
        default:
            respond(client, 405, "Method Not Allowed", "")
        }
    }

    private func handleCPAMgmt(_ client: SocketClient, _ req: String, _ method: String, _ target: String) {
        mgmtLock.lock()
        defer { mgmtLock.unlock() }
        cpaAuthHeader = req.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("authorization:") } ?? ""
        guard cpaAuthHeader.lowercased().hasPrefix("authorization: bearer test-key") else {
            respond(client, 401, "Unauthorized", "{\"error\":\"bad key\"}")
            return
        }
        // 读 body(PUT/PATCH):URLSession 常把 header+body 一并送达,先看分隔符后已有多少
        var bodyStr = ""
        if method == "PUT" || method == "PATCH" {
            if let sep = req.range(of: "\r\n\r\n") {
                bodyStr = String(req[sep.upperBound...])
            }
            if let r = req.lowercased().range(of: "content-length:"),
               let n = Int(req.lowercased()[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                   .prefix(while: { $0.isNumber })), n > 0, bodyStr.utf8.count < n {
                bodyStr += client.readBody(toLength: n - bodyStr.utf8.count)
            }
        }
        let path = target.split(separator: "?").first.map(String.init) ?? target
        switch (method, path) {
        case ("GET", "/v0/management/config.yaml"):
            let yaml = cpaYAML
            mgmtLock.unlock()
            respond(client, 200, "OK", yaml, contentType: "text/yaml")
            mgmtLock.lock()
        case ("PUT", "/v0/management/config.yaml"):
            cpaPutBody = bodyStr
            cpaYAML = bodyStr
            respond(client, 200, "OK", "{\"ok\":true}")
        case ("GET", "/v0/management/auth-files"):
            let items = cpaAuthFiles.keys.sorted().map { "{\"name\":\"\($0)\"}" }
            respond(client, 200, "OK", "{\"files\":[\(items.joined(separator: ","))]}")
        case ("GET", "/v0/management/auth-files/download"):
            if let q = target.range(of: "name=") {
                let name = target[q.upperBound...].removingPercentEncoding ?? ""
                if let data = cpaAuthFiles[name] {
                    respond(client, 200, "OK", data)
                    return
                }
            }
            respond(client, 404, "Not Found", "{\"error\":\"no file\"}")
        case ("PATCH", "/v0/management/auth-files/fields"):
            cpaPatchBody = bodyStr
            if let obj = try? JSONSerialization.jsonObject(with: Data(bodyStr.utf8)) as? [String: Any],
               let name = obj["name"] as? String, cpaAuthFiles[name] != nil {
                cpaPatchName = name
                if let pu = obj["proxy_url"] as? String,
                   var fileObj = try? JSONSerialization.jsonObject(with: Data(cpaAuthFiles[name]!.utf8)) as? [String: Any] {
                    fileObj["proxy_url"] = pu
                    cpaAuthFiles[name] = String(data: try! JSONSerialization.data(withJSONObject: fileObj), encoding: .utf8)
                }
                respond(client, 200, "OK", "{\"ok\":true}")
            } else {
                respond(client, 404, "Not Found", "{\"error\":\"auth file not found\"}")
            }
        default:
            respond(client, 404, "Not Found", "{}")
        }
    }
}

final class TCPServer {
    var port: Int = 0
    private var fd: Int32 = -1

    init() throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var opt: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(fd, 16)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bound = sockaddr_in()
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        port = Int(bound.sin_port.bigEndian)
    }

    func accept() -> SocketClient? {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let c = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(fd, $0, &len)
            }
        }
        guard c >= 0 else { return nil }
        return SocketClient(fd: c)
    }

    static func connect(host: String) -> SocketClient? {
        guard let sock = SocketClient.createTCP() else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t((host.split(separator: ":").last.flatMap { UInt16($0) } ?? 0).bigEndian)
        addr.sin_addr.s_addr = inet_addr(String(host.split(separator: ":").first ?? ""))
        let rc = withUnsafePointer(to: &addr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        })
        if rc != 0 {
            Darwin.close(sock)
            return nil
        }
        return SocketClient(fd: sock)
    }
}

final class SocketClient {
    private var fd: Int32
    init(fd: Int32) { self.fd = fd }
    static func createTCP() -> Int32? {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        return s >= 0 ? s : nil
    }
    func write(_ s: String) {
        s.withCString { _ = Darwin.send(fd, $0, strlen($0), 0) }
    }
    func readRequest() -> String? {
        readUntil("\r\n\r\n")
    }
    // 仅供 selectiveModelQuota 用:读满 POST body 拿 model 字段。
    // 带 SO_RCVTIMEO 兜底,绝不因对端不再发数据而死等(URLSession 可能已把 body
    // 和 header 分包、或根本不等 body)。其他 mode 的 mock 不调用它,行为不变。
    func readBody(toLength want: Int) -> String {
        var tv = timeval(tv_sec: 0, tv_usec: __darwin_suseconds_t(300 * 10_000)) // 3s
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        defer {
            var off = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &off, socklen_t(MemoryLayout<timeval>.size))
        }
        var got = ""
        var buf = [UInt8](repeating: 0, count: 1024)
        while got.utf8.count < want {
            let n = Darwin.recv(fd, &buf, min(buf.count, want - got.utf8.count), 0)
            if n <= 0 { break }   // 超时/关闭都退出,不死等
            got += String(decoding: buf[0..<n], as: UTF8.self)
        }
        return got
    }
    func readResponse() -> String {
        readUntil("\r\n\r\n") ?? ""
    }
    func readUntil(_ marker: String) -> String? {
        var buf = [UInt8](repeating: 0, count: 4096)
        var acc = ""
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            acc += String(decoding: buf[0..<n], as: UTF8.self)
            if acc.contains(marker) { break }
        }
        return acc.isEmpty ? nil : acc
    }
    func close() { Darwin.close(fd) }
}

enum APITesterTests {
    static func run(_ h: Harness) {
        h.runSuite("APITester.模型权限顺序") { t in
            let server = try MockHTTPServer(mode: .modelPermissions)
            let base = "http://127.0.0.1:\(server.port)/v1"
            for preferred in ["denied-model", "available-model"] {
                let result = APITester.test(url: base, key: "sk-fixture-model-scope", timeout: 2, preferredModel: preferred)
                t.expect(result.ok && !result.authFailed, "局部模型权限失败不应使有效 key 失效")
                t.equal(result.workingModels, ["available-model"], "权限模型顺序不影响验证结果")
            }
            t.equal(server.countRequests("/v1/chat/completions"), 4, "两种顺序都验证完两个模型")
            let invalid = try MockHTTPServer(mode: .chat401)
            let result = APITester.test(url: "http://127.0.0.1:\(invalid.port)/v1", key: "sk-fixture-invalid", timeout: 2)
            t.expect(!result.ok && result.authFailed, "明确认证失败仍保留失效状态")
            t.equal(invalid.countRequests("/v1/chat/completions"), 1, "明确认证失败仍及时结束")
        }
        h.runSuite("APITester.client policy denial is inconclusive") { t in
            let server = try MockHTTPServer(mode: .clientPolicy403)
            let result = APITester.test(
                url: "http://127.0.0.1:\(server.port)/v1",
                key: "sk-fixture-client-policy",
                timeout: 2
            )
            let health = Core.healthFor(result)
            t.expect(!result.ok, "渠道策略拒绝探测不能算验证通过")
            t.expect(!result.authFailed, "仅限 CLI 的 403 不应判定 key 失效")
            t.equal(health.health, "err", "客户端策略限制保留为状态未知的探测失败")
            t.contains(result.detail, "渠道策略限制探测客户端", "说明可在目标客户端手动验证")
            t.contains(result.detail, "key 状态未知", "明确保留凭据状态未知")
        }
        h.runSuite("APITester.client policy detection ignores unrelated CLI mentions") { t in
            let server = try MockHTTPServer(mode: .unrelatedCLIAuth401)
            let result = APITester.test(
                url: "http://127.0.0.1:\(server.port)/v1",
                key: "sk-fixture-invalid-with-cli-text",
                timeout: 2
            )
            t.expect(!result.ok && result.authFailed, "无关 CLI 文本不能掩盖普通认证失败")
            t.expect(!result.detail.contains("渠道策略限制探测客户端"), "无关 CLI 文本不触发客户端策略提示")
        }
        h.runSuite("APITester.client policy retries Codex-compatible identity") { t in
            let server = try MockHTTPServer(mode: .clientPolicyCodex)
            let base = "http://127.0.0.1:\(server.port)/v1"
            let result = APITester.test(url: base, key: "sk-fixture-codex-policy", timeout: 2,
                                        preferredModel: "gpt-codex-compatible")
            t.expect(result.ok, "明确要求 Codex CLI 的 provider 兼容探测后可用")
            t.expect(!result.authFailed, "兼容身份成功不得误报 key 失效")
            t.contains(result.detail, "Codex CLI 兼容身份探测通过", "结果说明实际使用兼容身份")
            t.expect(server.countRequests("/v1/models") >= 2, "先走标准身份，再走 Codex 兼容身份")

            let model = APITester.testModelChat(base: base, key: "sk-fixture-codex-policy",
                                                model: "gpt-codex-compatible", timeout: 2)
            t.expect(model.ok, "显式模型验证也复用 Codex 兼容身份")
            t.contains(model.detail, "Codex CLI 兼容身份探测通过", "显式模型结果说明兼容身份")
        }
        h.runSuite("APITester.client compatibility preserves quota and upstream failures") { t in
            for mode in [MockHTTPServer.Mode.clientPolicyCodexQuota, .clientPolicyCodexDegraded] {
                let server = try MockHTTPServer(mode: mode)
                let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1",
                                            key: "sk-fixture-codex-failure", timeout: 2,
                                            preferredModel: "gpt-codex-compatible")
                t.expect(!result.authFailed && !result.clientPolicyRestricted, "身份限制已解除，不再标记认证/策略未知")
                t.expect(!result.detail.contains("Codex CLI 兼容身份探测通过"), "无真实模型响应不能宣称通过")
                if mode == .clientPolicyCodexQuota {
                    t.equal(Core.healthFor(result).health, "quota", "保留兼容探测确认的额度耗尽")
                    t.equal(result.quotaModels, ["gpt-codex-compatible"], "保留具体额度不足模型")
                } else {
                    t.equal(Core.healthFor(result).health, "err", "上游失败归入异常")
                    t.expect(!result.ok, "503 不能通过")
                    t.contains(result.detail, "503", "保留实际失败而非先前客户端策略")
                    t.equal(result.failedModels, ["gpt-codex-compatible"], "保留模型失败证据")
                }
            }
        }
        h.runSuite("APITester.single model compatibility preserves actual failures") { t in
            let fixtures: [(MockHTTPServer.Mode, String)] = [
                (.clientPolicyCodexQuota, "429"), (.clientPolicyCodexDegraded, "503"), (.clientPolicyCodexAuth, "401")
            ]
            for (mode, status) in fixtures {
                let server = try MockHTTPServer(mode: mode)
                let result = APITester.testModelChat(base: "http://127.0.0.1:\(server.port)/v1",
                                                     key: "sk-fixture-single-compatible-failure",
                                                     model: "gpt-codex-compatible", timeout: 2)
                t.expect(!result.ok, "兼容身份未取得实际模型响应不能通过")
                t.contains(result.detail, status, "单模型入口保留兼容探测的真实 HTTP 状态")
                t.expect(!result.detail.contains("key 状态未知"), "已解除客户端策略限制后不回报原策略拒绝")
                t.expect(!result.detail.contains("兼容身份探测通过"), "失败不能显示验证通过")
            }
        }
        h.runSuite("APITester.client catalog restrictions cannot override working chat") { t in
            let server = try MockHTTPServer(mode: .clientPolicyCodexMixed)
            let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1",
                                        key: "sk-fixture-catalog-policy", timeout: 2,
                                        preferredModel: "gpt-codex-compatible")
            t.expect(result.ok && !result.authFailed, "目录受限不能覆盖普通身份下已通过的模型")
            t.equal(result.workingModels, ["gpt-codex-compatible"], "保留真实对话证据")
            t.equal(server.countRequests("/v1/chat/completions"), 1, "对话已通过时无需换身份重试")
        }
        h.runSuite("APITester.client compatibility keeps unverified gateway reachable") { t in
            let server = try MockHTTPServer(mode: .clientPolicyCodexGatewayOnly)
            let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1",
                                        key: "sk-fixture-codex-gateway-only", timeout: 2)
            t.expect(result.ok && result.reachabilityOnly, "兼容身份只能证明网关可达时保留可达状态")
            t.contains(result.detail, "尚未验证具体模型", "未验证模型时明确标注限制")
            t.expect(!result.detail.contains("Codex CLI 兼容身份探测通过"), "未验证模型不显示探测通过")
        }
        h.runSuite("APITester.空聊天响应") { t in
            let emptyResponses = [
                #"{"choices":[{"message":{}}]}"#,
                #"{"choices":[{"message":{"role":"assistant","content":""}}]}"#,
                "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\ndata: [DONE]\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: {\"error\":{\"message\":\"upstream failed\"}}\n\n",
                #"{"type":"message","content":[]}"#,
                "data: {\"type\":\"message_start\",\"message\":{\"role\":\"assistant\",\"content\":[]}}\n\ndata: {\"type\":\"message_stop\"}\n\n"
            ]
            for response in emptyResponses {
                let server = try MockHTTPServer(chatResponse: response)
                let base = "http://127.0.0.1:\(server.port)/v1"
                let result = APITester.test(url: base, key: "sk-fixture-empty-response", timeout: 2)
                t.expect(result.workingModels.isEmpty && result.reachabilityOnly, "空内容不能验证模型可用")
                t.expect(!APITester.testModelChat(base: base, key: "sk-fixture-empty-response", model: "gpt-test", timeout: 2).ok,
                         "显式模型验证同样拒绝空内容")
            }
            let successfulResponses = [
                #"{"choices":[{"message":{"content":"ok"}}]}"#,
                "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n",
                "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Let me think\"}}]}\n\ndata: [DONE]\n\n",
                #"{"choices":[{"message":{"tool_calls":[{"function":{"name":"lookup","arguments":"{}"}}]}}]}"#,
                #"{"type":"message","content":[{"type":"text","text":"ok"}]}"#,
                "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n",
                "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Let me think\"}}\n\n",
                #"{"type":"message","content":[{"type":"tool_use","name":"lookup","input":{}}]}"#
            ]
            for response in successfulResponses {
                let server = try MockHTTPServer(chatResponse: response)
                t.expect(APITester.testModelChat(base: "http://127.0.0.1:\(server.port)/v1", key: "sk-fixture-response", model: "gpt-test", timeout: 2).ok,
                         "有效 JSON、流式内容与推理内容仍通过")
            }
        }
        h.runSuite("APITester.specialized modalities are not text-chat failures") { t in
            let server = try MockHTTPServer(mode: .modalityCatalog)
            let base = "http://127.0.0.1:\(server.port)/v1"
            let result = APITester.test(url: base, key: "sk-modality-fixture", timeout: 2)
            t.expect(result.ok && !result.reachabilityOnly, "可用文本/视觉对话模型使 provider 验证通过")
            t.equal(Set(result.models), Set(["xing4.1-preview", "xing-vl2.0", "Xing-Video2.1", "xing-audio3.0", "xing-image2.0", "stepaudio-2.5-tts"]),
                    "专用模态模型仍保留在完整目录中")
            t.equal(Set(server.chatModelsRequested()), Set(["xing4.1-preview", "xing-vl2.0"]),
                    "文本探测跳过视频/音频/图片生成模型，但保留视觉对话模型")

            let mediaOnly = try MockHTTPServer(mode: .modalityCatalog)
            let mediaResult = APITester.test(url: "http://127.0.0.1:\(mediaOnly.port)/v1",
                                             key: "sk-media-only-fixture", timeout: 2,
                                             preferredModel: "Xing-Video2.1",
                                             probePool: ["Xing-Video2.1", "xing-audio3.0", "xing-image2.0"])
            t.expect(mediaResult.ok && mediaResult.reachabilityOnly,
                     "只选择专用模态时只报告网关可达，不把它误判为 chat 失败")
            t.equal(mediaOnly.chatModelsRequested(), [], "纯专用模态选择不发送文本聊天请求")
        }

        h.runSuite("APITester.specialized catalogs never probe placeholder chat models") { t in
            let models = ["Xing-Video2.1", "xing-audio3.0", "xing-image2.0", "stepaudio-2.5-tts"]
            for preferred in [nil, Optional(models[0])] {
                let server = try MockHTTPServer(mode: .specializedCatalog)
                let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1",
                                            key: "sk-specialized-catalog", timeout: 2, preferredModel: preferred)
                t.expect(result.ok && result.reachabilityOnly, "纯专用模型目录只证明目录可达")
                t.equal(result.models, models, "未显式选模型也保留完整专用目录")
                t.expect(result.workingModels.isEmpty && result.failedModels.isEmpty && result.modelProbePoints(at: 1).isEmpty,
                         "未进行模态验证时不制造通过或失败证据")
                t.equal(server.totalRequestCount, 1, "目录成功后不回退到 test 或其他文本接口")
                t.equal(server.chatModelsRequested(), [], "不向纯专用目录发送占位 chat 请求")
                t.contains(result.detail, "需对应接口验证", "说明模型的真实验证范围")
            }
        }

        h.runSuite("APITester.specialized catalog failures retain uncertainty") { t in
            let models = ["Xing-Video2.1", "xing-audio3.0", "xing-image2.0"]
            for mode in [MockHTTPServer.Mode.selectiveAuth, .notFound, .disconnectedCatalog] {
                let server = try MockHTTPServer(mode: mode)
                let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1", key: "sk-invalid-modality", timeout: 2,
                                            preferredModel: models[0], probePool: models)
                t.expect(!result.ok && result.workingModels.isEmpty, "目录认证失败或不可达时不能报告验证通过")
                t.equal(result.authFailed, mode == .selectiveAuth, "保留真实认证失败结果")
                t.expect(!result.reachabilityOnly, "失败的目录不能宣称网关可达")
                t.equal(result.transientFailure, mode == .disconnectedCatalog, "纯网络失败保留暂时性，HTTP 拒绝不属于暂时性")
                t.equal(server.countRequests("/v1/chat/completions") + server.countRequests("/v1/responses"), 0,
                        "专用模型不通过错误的文本协议补测")
            }
            let server = try MockHTTPServer(mode: .modalityCatalog)
            let check = APITester.testModelChat(base: "http://127.0.0.1:\(server.port)/v1", key: "sk-modality-direct", model: models[0])
            t.expect(!check.ok && server.totalRequestCount == 0, "单模型入口也不误发专用模型的文本请求")
            t.contains(check.detail, "需对应接口验证", "跳过原因明确可见")
            t.equal(APITester.chatProbeOrder(models), [], "全专用目录不退化为 test 占位请求")
            t.equal(APITester.configuredProbeOrder(models, preferred: models[0], modelProbeTimes: nil), [],
                    "专用模型不能通过 preferred 绕过筛选")
        }

        h.runSuite("APITester.specialized invalid catalog bodies are rejected") { t in
            let models = ["Xing-Video2.1", "xing-audio3.0"]
            let invalidBodies = [
                #"{"error":{"message":"upstream failed"}}"#,
                #"{"data":[],"error":{"message":"upstream failed"}}"#,
                #"{}"#,
                #"[]"#,
                #"{"data":null}"#,
                #"{"data":{}}"#,
                #"{"data":[{"name":"Xing-Video2.1"}]}"#,
                #"{"data":[{"id":42}]}"#,
                #"{"data":[{"id":""}]}"#,
                #"{"data":[{"id":"  "}]}"#,
                #"{"data":["Xing-Video2.1"]}"#,
                #"{"data":["#
            ]
            for (index, body) in invalidBodies.enumerated() {
                for pool in [nil, Optional(models)] {
                    let server = try MockHTTPServer(mode: .notFound, catalogResponses: ["/v1/models": body])
                    let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1", key: "sk-invalid-catalog-\(index)", timeout: 2,
                                                preferredModel: models[0], probePool: pool)
                    t.expect(!result.ok && !result.reachabilityOnly, "错误或畸形目录不能成为成功证据: \(body)")
                    t.expect(result.models.isEmpty && result.modelProbePoints(at: 1).isEmpty, "错误目录不产生模型或探测点")
                    t.expect(!result.authFailed && !result.transientFailure, "无认证或网络证据时不伪造失败原因")
                    t.equal(server.totalRequestCount, 1, "专用模型不能改用文本接口补测")
                    t.contains(result.detail, "模型目录", "明确说明目录失败")
                }
            }
        }

        h.runSuite("APITester.specialized catalog parsing boundaries") { t in
            for body in [#"{"data":[]}"#, #"{"data":[{"id":"Xing-Video2.1"}],"error":null}"#] {
                let server = try MockHTTPServer(mode: .notFound, catalogResponses: ["/v1/models": body])
                let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1", key: "sk-valid-media-catalog", timeout: 2,
                                            preferredModel: "Xing-Video2.1", probePool: ["Xing-Video2.1"])
                t.expect(result.ok && result.reachabilityOnly, "有效目录允许保留专用模型，但不证明模型可用")
                t.equal(server.totalRequestCount, 1, "空目录和专用目录都不发送文本请求")
                t.expect(result.modelProbePoints(at: 1).isEmpty, "仅目录可达没有模型采样")
            }
            let fallback = try MockHTTPServer(mode: .notFound, catalogResponses: [
                "/models": #"{"error":{"message":"wrong route"}}"#,
                "/v1/models": #"{"data":[{"id":"Xing-Video2.1"}]}"#
            ])
            let fallbackResult = APITester.test(url: "http://127.0.0.1:\(fallback.port)", key: "sk-catalog-route-fallback", timeout: 2,
                                                preferredModel: "Xing-Video2.1", probePool: ["Xing-Video2.1"])
            t.expect(fallbackResult.ok && fallbackResult.reachabilityOnly, "错误目录响应不阻止后续候选路径")
            t.equal(fallbackResult.models, ["Xing-Video2.1"], "仅使用真实目录里的模型")
            t.equal(fallback.totalRequestCount, 2, "继续验证第二个目录候选")

            let chat = try MockHTTPServer(mode: .modalityCatalog, catalogResponses: [
                "/v1/models": #"{"error":{"message":"catalog unavailable"}}"#
            ])
            let chatResult = APITester.test(url: "http://127.0.0.1:\(chat.port)/v1", key: "sk-invalid-catalog-valid-chat", timeout: 2,
                                            preferredModel: "xing4.1-preview", probePool: ["xing4.1-preview", "Xing-Video2.1"])
            t.expect(chatResult.ok && !chatResult.reachabilityOnly, "目录失败仍可用真实聊天响应验证已配置文本模型")
            t.equal(chatResult.workingModels, ["xing4.1-preview"], "成功来自实际文本模型")
            t.equal(chat.chatModelsRequested(), ["xing4.1-preview"], "仍跳过专用模型")
        }

        h.runSuite("APITester.catalog is not chat evidence") { t in
            let server = try MockHTTPServer(mode: .catalogOnly)
            let base = "http://127.0.0.1:\(server.port)/v1"
            let result = APITester.test(url: base, key: "sk-test-123", timeout: 2)
            t.expect(result.ok && result.reachabilityOnly, "目录 JSON 无法证明模型可用")
            t.equal(result.workingModels, [], "无模型通过真实聊天")
            t.equal(Core.healthFor(result).health, "reachable", "单独表示网关可达")
            t.expect(!APITester.testModelChat(base: base, key: "sk-test-123", model: "gpt-5.6-sol", timeout: 2).ok,
                     "模型验证拒绝目录 JSON")
        }
        h.runSuite("APITester.协议提示与冷却") { t in
            let native = try! MockHTTPServer(mode: .nativeAnthropic)
            let base = "http://127.0.0.1:\(native.port)/v1"
            t.expect(APITester.test(url: base, key: "sk-native0000000001", timeout: 2, styleHint: "anthropic").ok, "直接使用已保存协议")
            t.equal(native.countRequests("/v1/chat/completions"), 0, "跨轮探测不再试错")
            let changed = try! MockHTTPServer(mode: .dottedModels)
            let fallback = APITester.test(url: "http://127.0.0.1:\(changed.port)/v1", key: "sk-test", timeout: 2, styleHint: "anthropic")
            t.expect(fallback.ok, "保存的协议失效后回退识别")
            t.equal(fallback.style, "openai", "更新为实际协议")
            let limited = try! MockHTTPServer(mode: .nativeRetry)
            let limitedBase = "http://127.0.0.1:\(limited.port)/v1"
            let first = APITester.test(url: limitedBase, key: "sk-native0000000001", timeout: 2)
            let second = APITester.test(url: limitedBase, key: "sk-native0000000001", timeout: 2)
            t.expect(!first.ok && !second.ok && !second.authFailed, "冷却期间保持限流结果")
            t.expect(!first.skippedForCooldown && second.skippedForCooldown, "区分 HTTP 限流与冷却跳过")
            t.equal(limited.countRequests("/v1/messages"), 1, "冷却期间跳过重复聊天请求")
            t.contains(second.detail, "暂停重复探测", "解释冷却原因")
            _ = APITester.test(url: limitedBase, key: "sk-native0000000002", timeout: 2)
            t.equal(limited.countRequests("/v1/messages"), 2, "不同凭据单独冷却")
            Thread.sleep(forTimeInterval: 1.1)
            _ = APITester.test(url: limitedBase, key: "sk-native0000000001", timeout: 2)
            t.equal(limited.countRequests("/v1/messages"), 3, "冷却到期恢复探测")
        }
        h.runSuite("APITester.验证与请求去重") { t in
            for mode in [MockHTTPServer.Mode.emptyChat, .errorChat] {
                let server = try! MockHTTPServer(mode: mode)
                let result = APITester.testModelChat(base: "http://127.0.0.1:\(server.port)/v1", key: "sk-fake", model: "gpt-test", timeout: 2)
                t.expect(!result.ok, "200 空体/错误体不得验证成功: \(mode)")
            }
            let server = try! MockHTTPServer(mode: .nativeMultiple)
            let result = APITester.test(url: "http://127.0.0.1:\(server.port)/v1", key: "sk-native0000000001", timeout: 2)
            t.expect(result.ok, "多个原生模型可用")
            t.equal(result.workingModels.count, 3, "保留每个模型的探测结果")
            t.equal(server.countRequests("/v1/chat/completions"), 1, "协议已确认后不重复探测 OpenAI 路由")
            t.equal(server.countRequests("/v1/messages"), 3, "每个模型只发一次原生请求")
        }
        h.runSuite("APITester.Anthropic native") { t in
            for mode in [MockHTTPServer.Mode.nativeAnthropic, .nativeLimited, .nativeInvalid, .nativeBadModel] {
                let server = try! MockHTTPServer(mode: mode)
                let base = "http://127.0.0.1:\(server.port)/v1"
                let result = APITester.test(url: base, key: "sk-native0000000001", timeout: 2)
                t.equal(result.ok, mode == .nativeAnthropic, "native availability \(mode)")
                t.equal(result.authFailed, mode == .nativeInvalid, "native auth vs throttle/model error \(mode)")
                t.equal(result.style, "anthropic", "native detected despite OpenAI-shaped catalog \(mode)")
                if mode == .nativeAnthropic {
                    t.equal(result.workingModels, ["claude-sonnet-4-6"], "native verified models retained")
                    t.expect(APITester.testModelChat(base: base, key: "sk-native0000000001", model: "claude-sonnet-4-6", timeout: 2).ok, "explicit native model validation")
                }
                if mode == .nativeLimited { t.contains(result.detail, "429", "throttle status retained") }
            }
        }
        h.runSuite("APITester.探测轮换") { t in
            // 轮换语义:激活模型置顶,从未测过 > 最久未测,每轮仍只 4 个
            let models = ["m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8"]
            let now: TimeInterval = 1_000_000
            // 首轮(无历史):等价于原逻辑,不轮换
            let r0 = APITester.chatProbeOrder(models, preferred: "m3")
            t.equal(r0.count, 4, "[首轮] 仍只测 4 个")
            t.equal(r0.first, "m3", "[首轮] 激活模型置顶")

            // 三轮后:m1-m6 已有记录(时间递增),m7/m8 从未测过
            let times: [String: TimeInterval] = [
                "m1": now - 300, "m2": now - 200, "m3": now - 100,
                "m4": now - 500, "m5": now - 400, "m6": now - 250,
            ]
            let r1 = APITester.chatProbeOrder(models, preferred: "m3", modelProbeTimes: times)
            t.equal(r1.count, 4, "[轮换] 仍只测 4 个")
            t.equal(r1.first, "m3", "[轮换] 激活模型始终置顶")
            t.equal(Set(r1.suffix(3)), ["m7", "m8", "m4"], "[轮换] 从未测过优先,已测的最久未测优先(m4 最老)")

            // 全部测过一轮后:纯按最久未测轮换
            let times2 = Dictionary(uniqueKeysWithValues: models.map { ($0, now - 100) })
            let r2 = APITester.chatProbeOrder(models, preferred: "m3", modelProbeTimes: times2)
            t.equal(r2.first, "m3", "[全测过] 激活模型置顶")
            t.expect(!r2.suffix(3).contains("m3"), "[全测过] 激活模型不重复占槽")

            // 模型数 ≤4:不进入轮换分支,全量探测(原有行为)
            let small = ["a", "b", "c", "d"]
            let r3 = APITester.chatProbeOrder(small, preferred: "c", modelProbeTimes: ["a": now])
            t.equal(Set(r3), Set(small), "[≤4] 全量探测")
        }

        h.runSuite("APITester.导入模型优先") { t in
            // 真实事故(dc403556, 2026-09-23):用户只导入 3 个模型,探测却拿站点全量
            // 113 个模型轮换,两个导入的 GLM 排在 110 个未选模型后迟迟测不到,监控
            // 一直灰格;而中转站面板“看着是好的”。回归:导入模型必须排在目录发现之前
            let catalog = (["moonshotai/kimi-k3", "z-ai/glm-5.3-flash", "z-ai/glm-5.3"]
                           + (1...110).map { "other-\($0)" })
            let imported = ["moonshotai/kimi-k3", "z-ai/glm-5.3-flash", "z-ai/glm-5.3"]
            let now: TimeInterval = 1_000_000

            // 首轮(无历史):pref=kimi 置顶,两个 GLM 紧随其后,不得被目录模型挤掉
            let r0 = APITester.chatProbeOrder(catalog, preferred: "moonshotai/kimi-k3",
                                              importedModels: imported)
            t.equal(r0.first, "moonshotai/kimi-k3", "[首轮] 激活模型置顶")
            t.equal(Array(r0.suffix(3).prefix(2)), ["z-ai/glm-5.3-flash", "z-ai/glm-5.3"],
                    "[首轮] 导入模型占据 2、3 槽,优先于 110 个目录模型")
            t.expect(r0.count == 4 && r0[3].hasPrefix("other-"), "[首轮] 第 4 槽留给目录发现")

            // 轮换轮(有历史):GLM 仍未测 → 仍最优先;已测的目录模型不得插队
            let times = Dictionary(uniqueKeysWithValues: (1...110).map { ("other-\($0)", now - TimeInterval($0)) })
            let r1 = APITester.chatProbeOrder(catalog, preferred: "moonshotai/kimi-k3",
                                              modelProbeTimes: times, importedModels: imported)
            t.equal(Array(r1.prefix(3)), ["moonshotai/kimi-k3", "z-ai/glm-5.3-flash", "z-ai/glm-5.3"],
                    "[轮换] 从未测的导入模型压过 110 个从未测目录模型")

            // GLM 已测后:不再重复占槽,槽位让给目录轮换
            var times2 = times
            times2["z-ai/glm-5.3-flash"] = now - 10
            times2["z-ai/glm-5.3"] = now - 10
            let r2 = APITester.chatProbeOrder(catalog, preferred: "moonshotai/kimi-k3",
                                              modelProbeTimes: times2, importedModels: imported)
            t.expect(!r2.contains("z-ai/glm-5.3-flash") && !r2.contains("z-ai/glm-5.3"),
                    "[已测] 导入模型不重复占槽,目录轮换继续")

            // 站点列表里已下架的导入模型:不探测(站点列表为准),也不占槽
            let off = ["moonshotai/kimi-k3", "z-ai/glm-5.3", "removed-model"]
            let r3 = APITester.chatProbeOrder(catalog, preferred: "moonshotai/kimi-k3",
                                              importedModels: off)
            t.expect(!r3.contains("removed-model"), "[下架] 已下架的导入模型不探测")
            t.equal(r3[1], "z-ai/glm-5.3", "[下架] 在架导入模型仍优先")
        }

        // new-api/one-api 的 total_usage 是美分、hard_limit_usd 是美元:旧实现直接比较,
        // 「$100 额度用了 $5」被算成 500 >= 100 → 误判无余额
        h.runSuite("APITester.billing 余额单位") { t in
            guard let okSrv = try? MockHTTPServer(mode: .billingCentsOK),
                  let spentSrv = try? MockHTTPServer(mode: .billingCentsSpent) else {
                t.expect(false, "mock 启动失败")
                return
            }
            t.expect(APITester.checkBalance(url: "http://127.0.0.1:\(okSrv.port)", key: "sk-bill-1", timeout: 5) == .ok,
                     "用了 $5/$100 → 有余额")
            t.expect(APITester.checkBalance(url: "http://127.0.0.1:\(spentSrv.port)", key: "sk-bill-2", timeout: 5) == .zero,
                     "用了 $100/$100 → 无余额")
        }

        // SPA 兜底页对任意路径回 200 HTML:不能当作模型 chat 验证通过
        h.runSuite("APITester.chat 200 HTML 非可用") { t in
            guard let srv = try? MockHTTPServer(mode: .html200All) else {
                t.expect(false, "mock 启动失败")
                return
            }
            let r = APITester.testModelChat(base: "http://127.0.0.1:\(srv.port)", key: "sk-html-1", model: "gpt-5.6-sol", timeout: 5)
            t.expect(!r.ok, "200 HTML 不算模型可用: \(r.detail)")
        }

        h.runSuite("APITester") { t in
            guard let server = try? MockHTTPServer() else {
                t.expect(false, "mock server 启动失败")
                return
            }
            let base = "http://127.0.0.1:\(server.port)/v1"

            // 直连成功
            let ok = APITester.test(url: base, key: "sk-test-123", timeout: 5)
            t.expect(ok.ok, "直连可用: \(ok.detail)")
            t.expect(!ok.needsProxy, "直连成功不算 needsProxy")
            t.equal(ok.models, ["gpt-5.6-sol", "glm-5.2"], "模型列表解析")

            // 404 空 → 直连失败
            guard let bad = try? MockHTTPServer(mode: .notFound) else {
                t.expect(false, "mock 404 服务器失败")
                return
            }
            let fail = APITester.test(url: "http://127.0.0.1:\(bad.port)/v1", key: "sk-test-123", timeout: 5)
            t.expect(!fail.ok, "404 服务器判失败")

            // testModelChat:第一候选 404(路径不对)应继续试下一候选(/v1)→ 200
            let mc = APITester.testModelChat(base: "http://127.0.0.1:\(server.port)", key: "sk-test-123", model: "gpt-5.6-sol", timeout: 5)
            t.expect(mc.ok, "chat 候选 404 后命中 /v1: \(mc.detail)")

            // 404 + JSON error body(网关可达,模型校验类)→ 判定可用(ark plan 网关真实行为)
            if let gw = try? MockHTTPServer(mode: .gateway404) {
                let g = APITester.test(url: "http://127.0.0.1:\(gw.port)/api/plan/v3", key: "ark-test-123", timeout: 5)
                t.expect(g.ok, "404+JSON error 网关判可用: \(g.detail)")
            } else {
                t.expect(false, "mock gateway404 失败")
            }

            // 不可达地址 + 无代理 → 失败
            let unreachable = APITester.test(url: "http://10.255.255.1:9/v1", key: "sk-test-123", timeout: 3, proxy: nil)
            t.expect(!unreachable.ok, "不可达且无代理 → 失败")

            // 不可达地址 + 代理指向 mock(可转发) → needsProxy=true
            if let proxyServer = try? MockHTTPServer(proxy: true) {
                let via = APITester.test(
                    url: "http://10.255.255.1:9/v1", key: "sk-test-123", timeout: 3,
                    proxy: "http://127.0.0.1:\(proxyServer.port)"
                )
                t.expect(via.ok, "经代理可用: \(via.detail)")
                t.expect(via.needsProxy, "直连失败代理成功 → needsProxy 标记")
                t.contains(via.detail, "需代理", "detail 标注需代理")
            } else {
                t.expect(false, "mock proxy 失败")
            }

            // 不可达 + 假代理 → 仍失败
            let deadProxy = APITester.test(
                url: "http://10.255.255.1:9/v1", key: "sk-test-123", timeout: 3,
                proxy: "http://127.0.0.1:1"
            )
            t.expect(!deadProxy.ok, "代理也不可用 → 失败")

            // 回归(真实事故 tokenharbor 导入):区域封锁返回的正是 JSON 403(不是 HTML 盾页),
            // 旧口径标 authFailed → test() 短路 `direct.ok || direct.authFailed`,
            // 用户配好的代理一次都没跑,活 key 被判「失效」且导入被拒
            if let block = try? MockHTTPServer(mode: .regionBlock403) {
                let blockURL = "http://127.0.0.1:\(block.port)/v1"
                let noProxy = APITester.test(url: blockURL, key: "thk_live_test123", timeout: 5)
                t.expect(!noProxy.ok, "地域封锁且无代理 → 不可用")
                t.expect(!noProxy.authFailed, "地域封锁 403 不得判 key 失效: \(noProxy.detail)")
                if let px = try? MockHTTPServer(proxy: true) {
                    let via = APITester.test(
                        url: blockURL, key: "thk_live_test123", timeout: 5,
                        proxy: "http://127.0.0.1:\(px.port)"
                    )
                    t.expect(via.ok, "地域封锁 + 代理可达 → 必须补测代理: \(via.detail)")
                    t.expect(via.needsProxy, "经代理通过要标 needsProxy")
                } else {
                    t.expect(false, "mock proxy 失败")
                }
            } else {
                t.expect(false, "mock regionBlock403 失败")
            }

            // proxyDictionary:socks5 必须走 SOCKS 键(曾按 HTTP 代理建 session,
            // 对 SOCKS 端口发 CONNECT → 每 key 误判 err/dead → 小时级扫描清库)
            if let d = APITester.proxyDictionary(for: "socks5://127.0.0.1:7890") {
                t.expect(d[kCFNetworkProxiesSOCKSEnable as String] != nil, "socks5 用 SOCKS 键")
                t.expect(d[kCFNetworkProxiesHTTPEnable as String] == nil, "socks5 不得塞 HTTP 键")
            } else { t.expect(false, "socks5:// 应解析出字典") }
            // 裸 host:port 补全为 http 代理(曾 URL(string:) 返回 nil 静默回落直连)
            if let d = APITester.proxyDictionary(for: "127.0.0.1:7890") {
                t.expect(d[kCFNetworkProxiesHTTPEnable as String] != nil, "裸 host:port 按 http 代理")
            } else { t.expect(false, "裸 host:port 应解析出字典") }
            // 标准 http 代理键齐全,host/port 正确
            if let d = APITester.proxyDictionary(for: "http://127.0.0.1:7890") {
                t.equal(d[kCFNetworkProxiesHTTPProxy as String] as? String, "127.0.0.1", "http 代理 host")
                t.equal(d[kCFNetworkProxiesHTTPPort as String] as? Int, 7890, "http 代理 port")
            } else { t.expect(false, "http:// 应解析出字典") }
            // 空/无法识别 → nil(直连,而非用错字典把探测全打挂)
            t.expect(APITester.proxyDictionary(for: "") == nil, "空代理 = 直连")
            t.expect(APITester.proxyDictionary(for: "not a proxy") == nil, "非法形态 = 直连")
        }
    }
}
