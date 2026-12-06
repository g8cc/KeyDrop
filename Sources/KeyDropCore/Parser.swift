import Foundation

public struct ClashProxy: Codable {
    public var name: String
    public var type: String = "anytls"
    public var server: String
    public var port: Int
    public var uuid: String
    public var sni: String
    public var skipCertVerify: Bool = true
    public var udp: Bool = true
    public init(name: String, type: String = "anytls", server: String, port: Int, uuid: String, sni: String) {
        self.name = name
        self.type = type
        self.server = server
        self.port = port
        self.uuid = uuid
        self.sni = sni
    }
}

public enum Parser {

    private static let maxInputBytes = 8_000_000

    private struct Cand { let value: String; let lhs: String? }

    // MARK: - 正则编译缓存
    //
    // `String.range(of:options:.regularExpression)` 与 `replacingOccurrences(...)`
    // 每次调用都会重新编译一份 NSRegularExpression。key/模型判定是逐 token 的热路径:
    // 一次粘贴一万行 = 数万次编译,实测能吃掉秒级 CPU。模式全是静态字面量,
    // 按「选项 + 模式」缓存编译结果即可(缓存规模 = 代码里的模式数量,不会增长)。
    private static let regexLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    private static func compiled(_ pattern: String, _ options: NSRegularExpression.Options) -> NSRegularExpression? {
        let key = "\(options.rawValue)\u{1}\(pattern)"
        regexLock.lock()
        if let hit = regexCache[key] { regexLock.unlock(); return hit }
        regexLock.unlock()
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        regexLock.lock()
        regexCache[key] = re
        regexLock.unlock()
        return re
    }

    /// 等价于 `s.range(of: pattern, options: .regularExpression) != nil`(带选项)
    static func regexMatch(_ s: String, _ pattern: String, _ options: NSRegularExpression.Options = []) -> Bool {
        guard let re = compiled(pattern, options) else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// 等价于 `s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)`
    static func regexReplace(_ s: String, _ pattern: String, with template: String,
                             _ options: NSRegularExpression.Options = []) -> String {
        guard let re = compiled(pattern, options) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    public static func parse(_ raw: String, depth: Int = 0) throws -> ParsedKey {
        guard raw.utf8.count <= maxInputBytes else {
            throw ParseError.io("输入过大(超过 \(maxInputBytes / 1_000_000)MB),已拒绝解析")
        }
        let text = stripPasteNoise(normalizeFullWidth(raw)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ParseError.emptyInput }

        if depth < 3, !text.contains("\n") {
            let expanded = NSString(string: text).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
                return try parseFile(at: expanded, depth: depth)
            }
        }

        if depth < 3, isPureBase64(text), let data = base64DecodeLoose(text) {
            if data.count > 4, data[0] == 0x50, data[1] == 0x4B {
                return try parseZipData(data, depth: depth)
            }
            if let inner = String(data: data, encoding: .utf8) {
                if var r = try? parse(inner, depth: depth + 1) {
                    r.format = "base64>" + r.format
                    return r
                }
            }
        }

        return try parsePlain(text)
    }

    public static func parseWithFallback(_ raw: String) throws -> ParsedKey {
        let parsed: ParsedKey
        do {
            parsed = try parse(raw)
        } catch let ruleError {
            if let llm = LLMParser.extract(from: raw),
               let key = llm.key {
                var p = ParsedKey()
                p.key = key
                p.url = llm.url.flatMap(normalizeURL)
                p.apiStyle = llm.url.flatMap(apiStyle(for:))
                p.model = llm.model
                p.name = llm.name
                p.format = "llm"
                return p
            }
            throw ruleError
        }
        let suspicious = (parsed.model?.count ?? 0) > 50
            || (parsed.model?.contains("http") == true)
        // 多 key 粘贴不做 LLM 改写:LLM 只会提取一把 key,还可能幻觉截断覆盖 parsed.key,
        // 批量导入也不该多等一次 LLM 往返(15s 超时)
        if suspicious, extractAllKeys(raw).count <= 1,
           let llm = LLMParser.extract(from: raw),
           let key = llm.key, key != parsed.key {
            var p = ParsedKey()
            p.key = key
            p.url = llm.url.flatMap(normalizeURL) ?? parsed.url
            p.apiStyle = llm.url.flatMap(apiStyle(for:))
                ?? (p.url == parsed.url ? parsed.apiStyle : nil)
            p.model = llm.model ?? parsed.model
            p.name = llm.name ?? parsed.name
            p.format = "llm>" + parsed.format
            return p
        }
        return parsed
    }

    /// 批量 key 提取。识别口径必须与 classify 单 key 判定同源(looksLikeKey),
    /// 不能用前缀白名单:nvapi-/gsk_/sk-ant- 等厂商前缀会漏,
    /// 多 key 检测(allKeys.count > 1)不触发,批量导入退化为只导第一把
    public static func extractAllKeys(_ raw: String) -> [String] {
        let tokens = raw.split(whereSeparator: { $0.isNewline || $0 == " " || $0 == "\t" || $0 == "," || $0 == ";" })
            .map(String.init)
        var keys: [String] = []
        var seen = Set<String>()
        for token in tokens {
            // JSON 数组/markdown 引用包裹的批量粘贴:剥首尾引号与括号
            var t = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'[]"))
            // 裸域名先排除:28+ 字符域名串会过 looksLikeKey 通用分支(与 classify 的 URL 优先一致)
            guard !t.isEmpty, !looksLikeURL(t) else { continue }
            // base64 编码 key 先解码(如 c2st… → sk-…),否则写进配置的是密文
            if let d = decodeKeyIfBase64(t) { t = d }
            guard looksLikeKey(t), !seen.contains(t) else { continue }
            keys.append(t)
            seen.insert(t)
        }
        return keys
    }

    static func parseFile(at path: String, depth: Int = 0) throws -> ParsedKey {
        let lower = path.lowercased()
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        if isDir.boolValue {
            throw ParseError.io("不支持直接解析目录: \(path)。请拖入具体文件或 zip 文件。")
        }
        if lower.hasSuffix(".zip") {
            return try parseZipFile(path, depth: depth)
        }
        guard FileManager.default.fileExists(atPath: path) else {
            throw ParseError.io("文件不存在: \(path)")
        }
        // 先看大小再读:拖入/粘贴路径可能是任意大文件(镜像、日志、数据库),
        // 无条件 Data(contentsOf:) 会把整个文件读进内存,GB 级输入直接 OOM 崩溃。
        // 配置/凭据文件都是 KB 级,8MB 上限足够宽松。
        let maxFileBytes = 8_000_000
        if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int,
           size > maxFileBytes {
            throw ParseError.io("文件过大(\(size / 1_000_000)MB > \(maxFileBytes / 1_000_000)MB),已拒绝读取: \(path)")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        if data.count > maxFileBytes {
            throw ParseError.io("文件过大(\(data.count / 1_000_000)MB > \(maxFileBytes / 1_000_000)MB),已拒绝读取: \(path)")
        }
        if data.count > 4, data[0] == 0x50, data[1] == 0x4B {
            return try parseZipData(data, depth: depth)
        }
        guard let s = String(data: data, encoding: .utf8) else {
            throw ParseError.io("无法读取文件(非 UTF-8): \(path)")
        }
        var r = try parse(s, depth: depth + 1)
        r.format = "file>" + r.format
        r.sourceFile = path
        return r
    }

    // MARK: - plain text / json / multiline

    static func parsePlain(_ text: String) throws -> ParsedKey {
        let trimmed = normalizeQuotes(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            var p = ParsedKey()
            extractJSON(obj, into: &p)
            if p.key != nil {
                p.format = "json"
                applyOfficialURLFallback(&p, raw: text)
                return p
            }
        }
        // 整段不是合法 JSON 时,尝试「JSON 行 + 说明文字」形态
        // (newapi_channel_conn 等渠道导出常见:一行 JSON,后面跟活动说明与可用模型列表)。
        // 曾把这类粘贴当普通多行文本切碎:key 变垃圾碎片、URL 走官方 fallback 误猜成
        // api.deepseek.com(真实反馈 2026-11-12)
        let rawLines = trimmed.components(separatedBy: "\n")
        for (idx, l) in rawLines.enumerated() {
            let t = l.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("{"), t.hasSuffix("}"),
                  let d = t.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) else { continue }
            var jp = ParsedKey()
            extractJSON(obj, into: &jp)
            guard jp.key != nil else { continue }
            jp.format = "json"
            applyOfficialURLFallback(&jp, raw: text)
            // 剩余行只提取模型(标题/「可用模型:」列表),不能走 parseMultiline ——
            // 它没有 key 会抛错。跳过 [ 开头的日期/活动标题行
            let rest = rawLines.enumerated()
                .filter { (i, l) in
                    guard i != idx else { return false }
                    let tl = l.trimmingCharacters(in: .whitespaces)
                    // 跳过其余 JSON 行:它们是别的条目,不是说明文字
                    if tl.hasPrefix("{"), tl.hasSuffix("}"),
                       (try? JSONSerialization.jsonObject(with: Data(tl.utf8))) != nil { return false }
                    return true
                }
                .map { $0.element }
            let merged = extractModels(fromLines: rest)
            if !merged.isEmpty {
                var seen = Set<String>()
                jp.models = ((jp.models ?? []) + merged).filter { seen.insert($0).inserted }
                if jp.model == nil { jp.model = merged.first }
            }
            return jp
        }
        var p = try parseMultiline(trimmed)
        applyOfficialURLFallback(&p, raw: text)
        return p
    }

    /// 从说明行提取模型候选:剥首尾括号注解(「deepseek-v4.1-flash (会映射到 xx)」
    /// 曾整行因含空格被 looksLikeModel 拒绝而丢失),跳过 [ 开头的日期/活动标题行
    static func extractModels(fromLines lines: [String]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for l in lines {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") { continue }
            for tok in t.components(separatedBy: CharacterSet(charactersIn: " \t,，、;；:：")) {
                let c = cleanModelToken(tok)
                guard !c.isEmpty, looksLikeModel(c), !looksLikeKey(c),
                      !c.contains("不限"), !c.contains("免费"),
                      !c.contains("额度"), !c.contains("有效"), !c.contains("活动"),
                      seen.insert(c).inserted else { continue }
                out.append(c)
            }
        }
        return out
    }

    /// 剥模型 token 首尾的括号注解与引号
    static func cleanModelToken(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, t.hasPrefix("("), t.hasSuffix(")") { t = String(t.dropFirst().dropLast()) }
        if t.count >= 2, t.hasPrefix("（"), t.hasSuffix("）") { t = String(t.dropFirst().dropLast()) }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return t.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 官方站点 fallback

    /// 无 URL 时按名称/文本匹配官方提供商 base URL
    static let officialBaseURLs: [(pattern: String, url: String)] = [
        ("deepseek", "https://api.deepseek.com"),
        ("moonshot|kimi", "https://api.moonshot.cn/v1"),
        ("dashscope|qwen|通义", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("zhipu|glm|bigmodel", "https://open.bigmodel.cn/api/paas/v4"),
        ("openai|chatgpt", "https://api.openai.com/v1"),
        ("anthropic|claude", "https://api.anthropic.com"),
        ("gemini|generativelanguage|gemini官方", "https://generativelanguage.googleapis.com/v1beta/openai/"),
        ("groq", "https://api.groq.com/openai/v1"),
        ("mistral", "https://api.mistral.ai/v1"),
        ("nvidia|nvapi", "https://integrate.api.nvidia.com/v1"),
        ("volcengine|火山|ark", "https://ark.cn-beijing.volces.com/api/v3"),
        ("siliconflow|硅基流动", "https://api.siliconflow.cn/v1"),
        ("openrouter", "https://openrouter.ai/api/v1"),
        ("together", "https://api.together.xyz/v1"),
        ("fireworks", "https://api.fireworks.ai/inference/v1"),
        ("stepfun|阶跃", "https://api.stepfun.com/v1"),
        ("minimax|海螺", "https://api.minimaxi.com/v1"),
        ("讯飞|xfyun|spark", "https://spark-api-open.xf-yun.com/v1")
    ]

    public static func applyOfficialURLFallback(_ p: inout ParsedKey, raw: String) {
        guard p.url == nil else { return }
        let haystack = ((p.name ?? "") + " " + raw).lowercased()
        let hits = officialBaseURLs.filter { haystack.range(of: $0.pattern, options: .regularExpression) != nil }
        // 多家协议混提(如「兼容 OpenAI/Anthropic 接口」的中转站说明)不猜官方 URL,
        // 留空让上层报「缺 URL」,避免把中转站静默指向 api.openai.com
        guard hits.count == 1, let only = hits.first else { return }
        p.url = only.url
    }

    static func normalizeQuotes(_ s: String) -> String {
        s.replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "，", with: ",")
    }

    /// 拆分粘连 token:「标签:URL」形态。
    /// 场景:全角冒号「工具：https://x」经 normalizeFullWidth 转半角后无空格,
    /// 按空白切分得到「工具:https://x」整块;looksLikeURL 因 CJK 前缀判否,
    /// extractKey 兜底会把剥冒号后的字符串误判为 key(真实事故:scnet 导入失败)。
    private static func splitGluedToken(_ t: String) -> Cand {
        let cleaned = stripCJK(t)
        if looksLikeURL(cleaned) { return Cand(value: cleaned, lhs: nil) }
        // 懒惰前缀 ≤40 字符 + [:=] + 完整 scheme URL → 只留 URL 捕获组
        if regexMatch(cleaned, gluedLabeledURLPattern) {
            let urlPart = regexReplace(cleaned, gluedLabeledURLPattern, with: "$1")
            return Cand(value: urlPart, lhs: nil)
        }
        return Cand(value: stripQuotes(t), lhs: nil)
    }

    private static let gluedLabeledURLPattern = #"^.{0,40}?[:=]\s*((?:https?|socks5)://\S+)$"#

    /// Split a single line containing several labeled fields, for example:
    /// `baseurl: https://example.com/ key:<base64>`.
    /// The generic line parser cannot split on every colon because URLs contain
    /// colons too, so only recognized field labels at token boundaries are used.
    private static let inlineLabeledPattern = #"(?i)(?:^|[\s,;])((?:anthropic[_-](?:auth[_-]?token|api[_-]?key|base[_-]?url|model)|base[ _-]?url|baseurl|url|endpoint|host|api[ _-]?key|apikey|api-key|auth[ _-]?token|access[ _-]?token|token|secret|key|default[_-]?model|claude[_-]?model|model|provider[_-]?name|provider|name|label|title)(?:\s*\(\s*base64\s*\)|\s*\[\s*base64\s*\]|base64)?)\s*[:=]\s*"#

    private static func inlineLabeledFields(_ line: String) -> [Cand]? {
        guard let re = compiled(inlineLabeledPattern, []) else { return nil }
        let ns = line as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let matches = re.matches(in: line, range: fullRange)
        guard !matches.isEmpty else { return nil }

        var fields: [Cand] = []
        for (index, match) in matches.enumerated() {
            let label = ns.substring(with: match.range(at: 1)).lowercased()
            let valueStart = match.range.location + match.range.length
            let nextStart = index + 1 < matches.count
                ? matches[index + 1].range.location
                : ns.length
            guard valueStart <= nextStart else { continue }
            var value = ns.substring(with: NSRange(location: valueStart, length: nextStart - valueStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            value = stripQuotes(value)
            if !value.isEmpty {
                fields.append(Cand(value: value, lhs: label))
            }
        }
        return fields.isEmpty ? nil : fields
    }

    static func parseMultiline(_ text: String) throws -> ParsedKey {
        if text.hasPrefix("curl") {
            if let r = parseCurl(text) { return r }
        }
        let separator = separatorInstruction(text)
        let lines = text.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "---" && !isInstructionLine(String($0)) }

        guard !lines.isEmpty else { throw ParseError.emptyInput }

        var cands: [Cand] = []

        if lines.count == 1 {
            if let labeled = inlineLabeledFields(lines[0]) {
                return try classify(labeled, separator: separator)
            }
            let tokens = lines[0]
                .components(separatedBy: CharacterSet(charactersIn: " \t,;"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let hasAssignment = lines[0].range(of: #"(?:^|[\s,;])[A-Za-z_][A-Za-z0-9_.-]{0,59}\s*="#, options: .regularExpression) != nil
            let hasLabeledColon = lines[0].range(
                of: #"(?:^|[\s,;])[^:]{1,60}\s*:(?!/)"#,
                options: .regularExpression
            ) != nil && !lines[0].hasPrefix("http://") && !lines[0].hasPrefix("https://")

            if hasAssignment {
                var inline: [Cand] = []
                for token in tokens {
                    guard let eq = token.firstIndex(of: "=") else {
                        inline.append(Cand(value: token, lhs: nil))
                        continue
                    }
                    let lhs = String(token[..<eq]).trimmingCharacters(in: .whitespaces)
                    let value = String(token[token.index(after: eq)...])
                    if !lhs.isEmpty && !value.isEmpty {
                        inline.append(Cand(value: stripQuotes(value), lhs: lhs.lowercased()))
                    }
                }
                if !inline.isEmpty { return try classify(inline, separator: separator) }
            } else if tokens.count > 1 && !hasLabeledColon {
                for t in tokens { cands.append(splitGluedToken(t)) }
                return try classify(cands, separator: separator)
            }
        }

        for l in lines {
            var line = l.hasPrefix("export ") ? String(l.dropFirst(7)) : l
            line = stripInlineComment(line).trimmingCharacters(in: .whitespaces)
            // 说明文字可能在后续行；同一行的 URL/key 仍须按字段拆开，
            // 不能只在整个输入恰好一行时才识别。
            if let fields = inlineLabeledFields(line), fields.count > 1 {
                cands.append(contentsOf: fields)
                continue
            }
            var lhs: String? = nil
            var eq: String.Index? = nil
            // 冒号优先级高于等号:base64 key 自带 `=` 填充(如 `API Key: c2st…==`),
            // 若先认等号为赋值,会把 key 从中间劈开、剩余 `==` 当成值,整条粘贴解析失败
            let colon = line.firstIndex(of: ":")
            if let e = line.firstIndex(of: "="), line.distance(from: line.startIndex, to: e) < 60,
               colon == nil || e < colon! {
                let before = String(line[line.startIndex..<e]).trimmingCharacters(in: .whitespaces)
                let after = String(line[line.index(after: e)...]).trimmingCharacters(in: .whitespaces)
                if isAssignmentLabel(before), !after.isEmpty || colon == nil {
                    eq = e
                }
            }
            if ProcessInfo.processInfo.environment["KEYDROP_DEBUG_PARSE"] == "1" {
                FileHandle.standardError.write(Data("[dbg] line=\(line)\n".utf8))
            }
            if let eq {
                lhs = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
                line = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            } else if let ci = line.firstIndex(of: ":") {
                let pre = String(line[line.startIndex..<ci])
                // 标签冒号两侧允许空格(京东云控制台样式:"keybase64 : cGst…"),
                // 也允许带空格的英文复合标签("API Key:"、"Base URL:")。
                // 曾因只认无空格写法,标签被逐词切分漏进模型列表(真实事故:jdcloud 导入)
                let trimmedPre = pre.trimmingCharacters(in: .whitespaces)
                if pre.count < 60, !pre.contains("http"), isFieldLabel(trimmedPre) {
                    lhs = trimmedPre
                    line = String(line[line.index(after: ci)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    let tokens = line.components(separatedBy: CharacterSet.whitespaces)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    for t in tokens {
                        let cleaned = stripCJK(t)
                        if looksLikeURL(cleaned) { cands.append(Cand(value: cleaned, lhs: nil)) }
                        else { cands.append(splitGluedToken(t)) }
                    }
                    continue
                }
            }
            line = stripQuotes(line.trimmingCharacters(in: CharacterSet(charactersIn: ",;")))
            if line.isEmpty { continue }
            cands.append(Cand(value: line, lhs: lhs?.lowercased()))
        }
        if ProcessInfo.processInfo.environment["KEYDROP_DEBUG_PARSE"] == "1" {
            for c in cands {
                FileHandle.standardError.write(Data("[dbg] cand lhs=\(c.lhs ?? "nil") val=\(c.value.prefix(60))\n".utf8))
            }
        }
        return try classify(cands, separator: separator)
    }

    /// 「标签:值」里的标签。单词标签沿用旧规则(非空即认);
    /// 含空格时只接受 2~4 个英文词(API Key / Base URL / Default Model),
    /// 中文短句仍走逐词切分,不把说明文字当字段名。
    static func isFieldLabel(_ s: String) -> Bool {
        // key (Base64): 是凭据标签；括号注解不是可请求的模型名。
        let s = regexReplace(s, #"(?i)\s*(?:\(\s*base64\s*\)|\[\s*base64\s*\])$"#, with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return false }
        guard s.contains(" ") else { return true }
        let words = s.components(separatedBy: " ").filter { !$0.isEmpty }
        guard words.count >= 2, words.count <= 4, s.count <= 40 else { return false }
        return words.allSatisfy {
            $0.range(of: #"^[A-Za-z][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
        }
    }

    /// `=` 左侧是否是赋值标签:标识符形状(可含空格)。
    /// 额外排除「自身就能解出 key 的长 blob」——裸粘贴的 `c2st…==`
    /// 若在此处被当成赋值劈开,填充符 `==` 会变成值、key 会被截断。
    static func isAssignmentLabel(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 60,
              s.range(of: #"^[A-Za-z_][A-Za-z0-9_.\- ]*$"#, options: .regularExpression) != nil
        else { return false }
        if !s.contains(" "), s.count >= 20, decodeKeyIfBase64(s) != nil { return false }
        return true
    }

    // MARK: - 分隔符打码 key 重组

    /// 识别「去除 X 即可」类指令,返回分隔符 X(如 :diamond_suit: 或 emoji)
    private static func separatorInstruction(_ text: String) -> String? {
        // 原实现每次调用都 try! 编译正则:文本不含中文提示时也会白编译一次,
        // 且一旦模式写错直接 crash 整个进程(而非返回 nil)
        guard let re = compiled(separatorInstructionPattern, []) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let r = m.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        let s = ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static let separatorInstructionPattern =
        #"(?:去除|去掉|删除|移除)\s*[:：]?\s*(.+?)\s*(?:即可|就可以|使用|,|，|。|$)"#

    private static func isInstructionLine(_ line: String) -> Bool {
        regexMatch(line, #"(?:去除|去掉|删除|移除).*?(?:即可|就可以)"#)
    }

    /// key 行重组:剥字段标签 → 去分隔符 → 过滤非 key 字符(emoji/标点) → 校验
    private static func extractKey(_ t: String, _ sep: String?) -> String? {
        var s = stripCJK(t).trimmingCharacters(in: .whitespacesAndNewlines)
        var hadLabel = false
        if let r = s.range(of: #"^(?:key|api[-_]?key|token|secret|auth)(?:\s*[:=]\s*|\s+)"#, options: [.regularExpression, .caseInsensitive]) {
            s = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            hadLabel = true
        }
        // 从 curl / 请求头里直接复制的一行:`Authorization: Bearer <token>`。
        // 上面那条通用标签式吃不下它("auth" 后面跟的是 "orization"),整行含空格与冒号
        // 又必然过不了 key 校验 → 用户照文档粘一遍、报「未找到 API key」(真实反馈:
        // 天翼云 EAI 给的示例就是请求头形态 + JWT)
        if let r = s.range(of: #"^(?:(?:proxy-)?authorization|x-api-key)\s*[:=]\s*(?:bearer|basic|token)\s+"#, options: [.regularExpression, .caseInsensitive]) {
            s = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            hadLabel = true
        } else if let r = s.range(of: #"^(?:bearer|basic)\s+"#, options: [.regularExpression, .caseInsensitive]) {
            s = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            hadLabel = true
        }
        if let sep, !sep.isEmpty {
            let cleaned = s.replacingOccurrences(of: sep, with: "")
            if looksLikeKey(cleaned) { return cleaned }
        }
        let filtered = s.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "+-/_.=".contains($0)) }
        if filtered != s, looksLikeKey(filtered) { return filtered }
        if looksLikeKey(s) { return s }
        // 带 key 标签的短 token(如 keyhub 的 APIKEY linuxdo):无空格非 URL 即可
        if hadLabel, !s.isEmpty, !s.contains(" "), !s.contains("\t"),
           s.range(of: #"^[\x21-\x7E]+$"#, options: .regularExpression) != nil,
           !looksLikeURL(s) {
            return s
        }
        return nil
    }

    // MARK: - curl

    private static func shellTokenize(_ s: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        var quote: Character? = nil
        var escaped = false
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                cur.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" {
                if i + 1 < chars.count, chars[i + 1] == "\n" {
                    i += 2
                    continue
                }
                escaped = true
                i += 1
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else if ch == "\\", q == "\"" {
                    escaped = true
                } else {
                    cur.append(ch)
                }
                i += 1
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                i += 1
                continue
            }
            if ch.isWhitespace {
                if !cur.isEmpty {
                    tokens.append(cur)
                    cur = ""
                }
                i += 1
                continue
            }
            cur.append(ch)
            i += 1
        }
        if !cur.isEmpty { tokens.append(cur) }
        return tokens
    }

    static func parseCurl(_ raw: String) -> ParsedKey? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("curl ") || trimmed.hasPrefix("curl\t") || trimmed == "curl" else { return nil }
        let tokens = shellTokenize(trimmed)
        guard tokens.count >= 2, tokens[0] == "curl" else { return nil }

        var url: String? = nil
        var style: String? = nil
        var key: String? = nil
        var model: String? = nil

        func takeKey(_ k: String) {
            guard key == nil else { return }
            if looksLikeKey(k) {
                key = k
            } else if let d = decodeKeyIfBase64(k), looksLikeKey(d) {
                key = d
            }
        }

        var i = 1
        while i < tokens.count {
            let t = tokens[i]
            switch t {
            case "-H", "--header":
                if i + 1 < tokens.count {
                    i += 1
                    let h = tokens[i]
                    if let c = h.firstIndex(of: ":") {
                        let hn = String(h[..<c]).trimmingCharacters(in: .whitespaces).lowercased()
                        let hv = String(h[h.index(after: c)...]).trimmingCharacters(in: .whitespaces)
                        if hn == "authorization" {
                            if hv.lowercased().hasPrefix("bearer ") {
                                takeKey(String(hv.dropFirst(7)).trimmingCharacters(in: .whitespaces))
                            } else {
                                takeKey(hv)
                            }
                        } else if hn.contains("key") || hn.contains("token") {
                            takeKey(hv)
                        }
                    }
                }
            case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii", "--data-urlencode":
                if i + 1 < tokens.count {
                    i += 1
                    let body = tokens[i]
                    if let data = body.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        if model == nil, let m = obj["model"] as? String, !m.isEmpty {
                            model = m
                        }
                        for fk in ["api_key", "apikey", "api-key", "key", "token", "auth_token"] {
                            if key == nil, let k = obj[fk] as? String { takeKey(k) }
                        }
                    }
                }
            case "-u", "--user":
                if i + 1 < tokens.count {
                    i += 1
                    if let c = tokens[i].firstIndex(of: ":") {
                        takeKey(String(tokens[i][tokens[i].index(after: c)...]))
                    }
                }
            case "--url":
                if i + 1 < tokens.count {
                    i += 1
                    if url == nil, let u = normalizeURL(tokens[i]) {
                        url = u; style = apiStyle(for: tokens[i])
                    }
                }
            case "-X", "--request", "-o", "--output", "--output-file":
                i += 1
            default:
                if t.hasPrefix("-") { break }
                if url == nil, let u = normalizeURL(t) {
                    url = u; style = apiStyle(for: t)
                } else {
                    takeKey(t)
                }
            }
            i += 1
        }

        if let u = url, let comp = URLComponents(string: u) {
            for item in comp.queryItems ?? [] {
                let n = item.name.lowercased()
                if model == nil, n == "model", let v = item.value, !v.isEmpty {
                    model = v
                }
                if key == nil, ["api_key", "apikey", "key", "token"].contains(n), let v = item.value {
                    takeKey(v)
                }
            }
        }

        guard let k = key else { return nil }
        var p = ParsedKey()
        p.key = k
        p.url = url
        p.apiStyle = style
        p.model = model
        p.format = "curl"
        return p
    }

    private static func stripInlineComment(_ s: String) -> String {
        var quoted: Character? = nil
        var escaped = false
        for i in s.indices {
            let ch = s[i]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && quoted != nil {
                escaped = true
                continue
            }
            if ch == "\"" || ch == "'" {
                if quoted == ch { quoted = nil }
                else if quoted == nil { quoted = ch }
                continue
            }
            if ch == "#", quoted == nil {
                let before = i > s.startIndex ? s[s.index(before: i)] : " "
                if before.isWhitespace { return String(s[..<i]) }
            }
        }
        return s
    }

    private static func stripQuotes(_ s: String) -> String {
        if s.count >= 2,
           (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    /// base16/hex 编码 key(如 736b2d… = "sk-…"):纯 hex、偶数长度、解码为 ASCII key
    static func decodeKeyIfHex(_ t: String) -> String? {
        let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 32, cleaned.count % 2 == 0,
              cleaned.range(of: #"^[0-9a-fA-F]+$"#, options: .regularExpression) != nil
        else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(cleaned.count / 2)
        var it = cleaned.makeIterator()
        while let hi = it.next(), let lo = it.next() {
            guard let h = UInt8(String(hi), radix: 16), let l = UInt8(String(lo), radix: 16) else { return nil }
            bytes.append(h << 4 | l)
        }
        guard let inner = String(bytes: bytes, encoding: .utf8) else { return nil }
        let stripped = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, isRealKey(stripped) else { return nil }
        return stripped
    }

    static func decodeKeyIfBase64(_ t: String, depth: Int = 0) -> String? {
        guard depth < 3 else { return nil }
        let cleaned = stripCJK(t)
        if let hex = decodeKeyIfHex(cleaned) { return hex }
        guard let match = cleaned.range(of: #"[A-Za-z0-9+/_-]{16,}={0,2}"#, options: .regularExpression),
              match.lowerBound == cleaned.startIndex || cleaned[..<match.lowerBound].allSatisfy({ !$0.isASCII || $0 == "(" || $0 == ")" || $0 == "," || $0 == ";" })
        else { return nil }
        let clean = String(cleaned[match])
        guard isPureBase64(clean),
              let data = base64DecodeLoose(clean),
              let inner = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = stripCJK(trimmed)
        if !stripped.isEmpty, stripped.count < clean.count, isRealKey(stripped) {
            return stripped
        }
        if stripped.count < clean.count, isPureBase64(stripped) {
            return decodeKeyIfBase64(stripped, depth: depth + 1)
        }
        return nil
    }

    private static func isRealKey(_ s: String) -> Bool {
        guard s.count >= 16, s.count <= 256 else { return false }
        guard s.range(of: #"^[\x21-\x7E]+$"#, options: .regularExpression) != nil else { return false }
        if s.contains(":") { return false }
        if s.range(of: #"^(sk|ak|key|pk|cr|sp|dk|bk|rk|fk|tk|xk|wk|zk|gk|vk|nk|mk|hk|csk|gsk|sk-or|sk-ant|sk_tr|cfut|nvapi|ms)[-_]"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if s.count >= 28, s.range(of: #"^[A-Za-z0-9_\-./=]+$"#, options: .regularExpression) != nil {
            if s.range(of: #"^[A-Za-z0-9+/]{10,}={0,2}$"#, options: .regularExpression) != nil { return false }
            return true
        }
        return false
    }

    private static func classify(_ cands: [Cand], separator: String? = nil) throws -> ParsedKey {
        var urls: [(url: String, style: String?)] = []
        var keys: [String] = []
        var rest: [(String, String?)] = []

        for c in cands {
            let t = c.value
            if let lhs = c.lhs {
                if lhs.contains("url") || lhs.contains("endpoint") || lhs.contains("host") {
                    if let url = normalizeURL(t) { urls.append((url, apiStyle(for: t))); continue }
                }
                if lhs.contains("key") || lhs.contains("token") || lhs.contains("secret") {
                    if let decoded = decodeKeyIfBase64(t) { keys.append(decoded); continue }
                    if let k = extractKey(t, separator) { keys.append(k); continue }
                    // 标签行(keyhub 式 APIKEY: xxx)短 token 也接受。
                    // 但必须是「像凭据」的 token:至少 6 字符且含字母数字,
                    // 否则 base64 残片 `==` / `=` 会被当成 key 写进下游配置
                    let bare = t.trimmingCharacters(in: .whitespaces)
                    if bare.count >= 6,
                       bare.range(of: "[A-Za-z0-9]", options: .regularExpression) != nil,
                       !bare.contains(" "), !bare.contains("\t"),
                       bare.range(of: #"^[\x21-\x7E]+$"#, options: .regularExpression) != nil,
                       !looksLikeURL(bare), !looksLikeModel(bare) {
                        keys.append(bare)
                        continue
                    }
                }
            }
            if looksLikeURL(t), let u = normalizeURL(t) { urls.append((u, apiStyle(for: t))) }
            else if let decoded = decodeKeyIfBase64(t) { keys.append(decoded) }
            else if let k = extractKey(t, separator) { keys.append(k) }
            else { rest.append((t, c.lhs)) }
        }

        guard let key = keys.first else {
            throw ParseError.noKeyFound("识别到 \(cands.count) 行文本但无 key 特征(sk-*/ak-*/长令牌/KEY=值)。")
        }

        var p = ParsedKey()
        p.key = applySuffixInstructions(key, rest: rest)
        p.url = urls.first?.url
        p.apiStyle = urls.first?.style
        p.format = cands.count > 1 ? "multiline" : "single"

        if keys.count == 1 {
            let vals = rest.filter { value, label in
                if let label, label.contains("model") || label.contains("模型") { return true }
                let lower = value.lowercased()
                // 协议说明中的 Claude/OpenAI 是协议家族，不是可请求的模型 ID。
                return !((lower.contains("协议") || lower.contains("protocol")) &&
                         (lower.contains("anthropic") || lower.contains("claude") || lower.contains("openai")))
            }.map { $0.0 }
            if let m = rest.first(where: { ($0.1 ?? "").contains("model") || ($0.1 ?? "").contains("模型") }) {
                // 逗号分隔的多模型列表("Models: a, b, c")只取第一个作激活模型,
                // 整串当模型名探测必然失败
                let list = m.0.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                p.model = list.first ?? m.0
            }
            // 模型候选:整行像模型直接用;否则拆 token 剥注解再试
            // ("deepseek-v4.1-flash (会映射到 xx)" 曾整行因含空格丢失)
            let modelCands: [String] = {
                var out: [String] = []
                var seen = Set<String>()
                for v in vals {
                    if v.hasPrefix("[") { continue }   // [日期] 活动标题行
                    if looksLikeModel(v) {
                        if seen.insert(v).inserted { out.append(v) }
                        continue
                    }
                    for tok in v.components(separatedBy: " ") {
                        let c = cleanModelToken(tok)
                        // 拆出来的短 token 收紧门槛,防把名称行("DeepSeek V4 Flash")拆碎污染
                        guard c.count >= 6, looksLikeModel(c), seen.insert(c).inserted else { continue }
                        out.append(c)
                    }
                }
                return out
            }()
            if p.model == nil { p.model = modelCands.first }
            var extraModels: [String] = []
            if modelCands.isEmpty {
                for v in vals { extraModels.append(contentsOf: modelTokens(from: v)) }
            }
            p.models = (modelCands.isEmpty ? (extraModels.isEmpty ? nil : extraModels) : modelCands)
            if p.model == nil { p.model = extraModels.first }
            if let n = rest.first(where: {
                let l = $0.1 ?? ""
                return l.contains("name") || l.contains("provider") || l.contains("名称") || l.contains("名字")
            }) {
                p.name = n.0
            } else {
                let nameCands = vals.filter { isNameLike($0) && !modelCands.contains($0) && !extraModels.contains($0) }
                if let n = nameCands.first {
                    p.name = n
                }
            }
            if vals.count == 1, p.model == nil {
                if looksLikeModel(vals[0]) { p.model = vals[0] }
                else if isNameLike(vals[0]) { p.name = p.name ?? vals[0] }
            } else if vals.count == 2, p.model == nil {
                if isNameLike(vals[0]) { p.name = vals[0] }
                if isNameLike(vals[1]) { p.model = vals[1] }
                if looksLikeModel(vals[0]) && !looksLikeModel(vals[1]) {
                    p.name = vals[1]; p.model = vals[0]
                }
            }
        }
        return p
    }

    /// 从噪音行提取模型名(如 "500rmb的余额,DeepSeek-V4-Flash-0731和DeepSeek-V4-Pro-0813")
    private static func modelTokens(from s: String) -> [String] {
        let withSeqs = s
            .replacingOccurrences(of: "和", with: ",")
            .replacingOccurrences(of: "及", with: ",")
            .replacingOccurrences(of: "与", with: ",")
            .replacingOccurrences(of: "或", with: ",")
        let tokens = withSeqs.components(separatedBy: CharacterSet(charactersIn: ",，、; "))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let cleaned = stripCJK(withSeqs)
        let cleanedTokens = cleaned.components(separatedBy: CharacterSet(charactersIn: ",，、; "))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var out: [String] = []
        for (i, t) in cleanedTokens.enumerated() {
            // 原 token 含中文 → 名称/描述(如 "deepseek官方api"→"deepseekapi"),非模型
            let origHasCJK = i < tokens.count && tokens[i].unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            if origHasCJK { continue }
            if looksLikeModel(t) {
                let l = t.lowercased()
                if l.range(of: #"(claude|gpt|gemini|glm|kimi|qwen|deepseek|grok|opus|sonnet|haiku|mistral|llama|minimax|mimo|longcat|codex)"#, options: .regularExpression) != nil
                    || l.range(of: #"v\d"#, options: .regularExpression) != nil {
                    out.append(t)
                }
            }
        }
        return out
    }

    private static func applySuffixInstructions(_ key: String, rest: [(String, String?)]) -> String {
        var result = key
        for (line, _) in rest {
            if line.contains("去掉后缀") || line.contains("去掉尾巴") || line.contains("去掉") || line.contains("删除后缀") || line.contains("移除后缀") || line.contains("去掉尾缀") {
                if let r = line.range(of: #"(?:去掉|删除|移除)(?:后缀|尾巴|尾缀)?[_:：]?\s*([A-Za-z0-9_\-]+)"#, options: .regularExpression),
                   let match = line[r].range(of: #"[A-Za-z0-9_\-]+$"#, options: .regularExpression) {
                    let suffix = String(line[match])
                    let cands = [suffix, "_" + suffix]
                    for c in cands where result.hasSuffix(c) {
                        result = String(result.dropLast(c.count))
                        break
                    }
                }
            }
        }
        return result
    }

    /// 中文字段标签词:是「键名」不是「值」。单行 token 化后标签会独立成 token,
    /// 不排除的话「模型 gpt-5.6-sol」会把「模型」当成条目名称写进历史
    static let labelWords: Set<String> = [
        "模型", "名称", "名字", "密钥", "秘钥", "令牌", "地址", "接口",
        "站点", "网站", "官网", "备注", "说明", "过期",
        "key", "keys", "api", "apikey", "api_key", "token", "url", "name", "model", "base"
    ]

    private static func isNameLike(_ s: String) -> Bool {
        let noise: [Character] = [",", ".", ";", "、", ":", "|", "$", "！", "？", "!", "?"]
        let l = s.lowercased()
        // keyhub 类说明行(如 动态RPM/静态RPM/请求速率)不是名字
        if l.contains("rpm") || l.contains("限流") || l.contains("额度") || l.contains("余额") {
            return false
        }
        // 纯标签词不是名字
        if labelWords.contains(l) { return false }
        return s.count >= 2 && s.count <= 40
            && !s.contains(where: { noise.contains($0) })
            && !s.contains(where: { $0.isWhitespace })
            && !looksLikeURL(s)
            && !looksLikeKey(s)
            && !looksLikeModel(s)
    }

    // MARK: - JSON extraction

    static let keyFieldPriority = ["anthropic_auth_token", "anthropic_api_key", "api_key", "apikey", "api-key", "auth_token", "access_token", "token", "secret", "key"]
    static let urlFieldPriority = ["anthropic_base_url", "base_url", "baseurl", "base-url", "endpoint", "anthropic_api_url", "url"]
    static let modelFieldPriority = ["anthropic_model", "model", "default_model", "claude_model"]
    static let nameFieldPriority = ["provider_name", "provider", "name", "label", "title"]

    static func extractJSON(_ obj: Any, into p: inout ParsedKey) {
        var keyCandidates: [(Int, String)] = []
        var urlCandidates: [(Int, String, String?)] = []
        var modelCandidates: [(Int, String)] = []
        var nameCandidates: [(Int, String)] = []
        collectJSON(obj, keyC: &keyCandidates, urlC: &urlCandidates, modelC: &modelCandidates, nameC: &nameCandidates)

        if p.key == nil, let best = keyCandidates.min(by: { $0.0 < $1.0 }) {
            var k = stripCJK(best.1)
            if let d = decodeKeyIfBase64(k), looksLikeKey(d) { k = d }
            p.key = k
        }
        if p.url == nil, let best = urlCandidates.min(by: { $0.0 < $1.0 }) {
            p.url = best.1; p.apiStyle = best.2
        }
        if p.model == nil, let best = modelCandidates.min(by: { $0.0 < $1.0 }) { p.model = best.1 }
        if p.name == nil, let best = nameCandidates.min(by: { $0.0 < $1.0 }) { p.name = best.1 }
    }

    private static func collectJSON(_ v: Any, keyC: inout [(Int, String)], urlC: inout [(Int, String, String?)], modelC: inout [(Int, String)], nameC: inout [(Int, String)]) {
        if let d = v as? [String: Any] {
            for (k, val) in d {
                let kl = k.lowercased()
                if let s = val as? String, !s.isEmpty {
                    if let i = keyFieldPriority.firstIndex(of: kl), looksLikeKey(s) { keyC.append((i, s)) }
                    else if kl == "apikey" || kl == "sk", looksLikeKey(s) { keyC.append((9, s)) }
                    if let i = urlFieldPriority.firstIndex(of: kl), let url = normalizeURL(s) { urlC.append((i, url, apiStyle(for: s))) }
                    if let i = modelFieldPriority.firstIndex(of: kl), s.count < 80, !s.contains("\n") { modelC.append((i, s)) }
                    if let i = nameFieldPriority.firstIndex(of: kl), s.count < 50, !s.contains("\n"), !looksLikeURL(s) { nameC.append((i, s)) }
                } else {
                    collectJSON(val, keyC: &keyC, urlC: &urlC, modelC: &modelC, nameC: &nameC)
                }
            }
        } else if let arr = v as? [Any] {
            for e in arr { collectJSON(e, keyC: &keyC, urlC: &urlC, modelC: &modelC, nameC: &nameC) }
        }
    }

    // MARK: - zip

    static func parseZipData(_ data: Data, depth: Int = 0) throws -> ParsedKey {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("keydrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let zipFile = tmp.appendingPathComponent("input.zip")
        try data.write(to: zipFile)
        return try parseZipFile(zipFile.path, depth: depth)
    }

    static func parseZipFile(_ path: String, depth: Int = 0) throws -> ParsedKey {
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("keydrop-x-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        // 解压前先用 unzip -l 预检总解压量:50MB 限制必须发生在任何落盘之前,
        // 否则 10GB 解压量的 zip bomb 会先撑爆磁盘,检查来不及生效。
        // 必须统计【所有】条目 —— 旧实现跳过 size > 1.5MB 的条目,而解压命令
        // (unzip -o -q -j)对它们照解不误,解压后的检查又同样跳过它们:
        // 2000 个 2MB 的条目 = 4GB 落盘,两道检查都算作 0,防护完全失效。
        // 条目数同样在预检阶段卡住:百万个 0 字节条目能通过体积检查,
        // 却在枚举阶段撑爆内存。
        let listProc = Process()
        listProc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        listProc.arguments = ["-l", path]
        let listPipe = Pipe()
        listProc.standardOutput = listPipe
        listProc.standardError = FileHandle.nullDevice
        guard (try? listProc.run()) != nil else {
            throw ParseError.io("无法预检 zip 文件")
        }
        let listData: Data
        do {
            listData = try readPipeBounded(listPipe, maxBytes: 4_000_000, process: listProc)
        } catch {
            listProc.terminate()
            listProc.waitUntilExit()
            throw error
        }
        listProc.waitUntilExit()
        guard listProc.terminationStatus == 0 else {
            throw ParseError.io("无法读取 zip 目录")
        }
        guard let text = String(data: listData, encoding: .utf8) else {
            throw ParseError.io("zip 目录不是有效 UTF-8")
        }
        var preTotal = 0
        var preCount = 0
        for line in text.split(separator: "\n") {
            // 行格式: "  12345  2024-01-01 12:00   name";表头/分隔线不含纯数字首列,自动跳过
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4,
                  parts[1].count == 10,
                  parts[2].contains(":"),
                  let size = Int(parts[0]), size >= 0 else { continue }
            if line.contains("__MACOSX") { continue }
            preCount += 1
            let (sum, overflow) = preTotal.addingReportingOverflow(size)
            guard !overflow, sum <= 50_000_000 else {
                throw ParseError.io("zip 解压总量超过 50MB(疑似 zip bomb),已中止")
            }
            preTotal = sum
            if preCount > 200 {
                throw ParseError.io("zip 内文件数超过 200,已中止")
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-o", "-q", "-j", path, "-d", outDir.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice  // 未读的 Pipe 在子进程输出超 64KB 时会双方互等死锁
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw ParseError.io("zip 解压失败: \(errText.prefix(200))")
        }

        var files: [(URL, Int)] = []
        var totalSize = 0
        let maxTotalSize = 50_000_000  // 50MB:zip bomb 防护
        if let en = FileManager.default.enumerator(at: outDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in en {
                let p = url.path
                if p.contains("__MACOSX") || p.contains("node_modules") { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true else { continue }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue else { continue }
                let size = ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                // 体积计入总量(即使随后因过大不参与解析):预检已把总量卡在 50MB,
                // 这里再兜一层,防 unzip 对压缩包声称大小与实际落盘不符的情况
                totalSize += size
                if totalSize > maxTotalSize {
                    throw ParseError.io("zip 解压总量超过 \(maxTotalSize / 1_000_000)MB(疑似 zip bomb),已中止")
                }
                // 条目数上限在枚举中就检查,不等枚举完 —— 否则先撑爆内存再报错
                if files.count > 200 {
                    throw ParseError.io("zip 内文件数超过 200,已中止")
                }
                // 超大单文件不参与解析(解析是全文读进内存):配置/凭据文件不可能这么大
                if size > 1_500_000 { continue }
                files.append((url, priority(ext: url.pathExtension.lowercased())))
            }
        }
        if files.count > 200 {
            throw ParseError.io("zip 内文件数超过 200(\(files.count)),已中止")
        }
        files.sort { $0.1 < $1.1 }

        var best: ParsedKey? = nil
        var urlBorrow: (url: String, style: String?)? = nil
        for (url, _) in files {
            guard let data = try? Data(contentsOf: url),
                  let s = String(data: data, encoding: .utf8) else { continue }
            if let r = try? parse(s, depth: depth + 1) {
                if r.key != nil, best == nil || r.score > best!.score { best = r; best?.sourceFile = url.lastPathComponent }
                if let url = r.url, urlBorrow == nil { urlBorrow = (url, r.apiStyle) }
            }
        }
        guard var found = best else {
            throw ParseError.noKeyFound("zip 内扫描了 \(files.count) 个文件,未找到 key。")
        }
        if found.url == nil, let borrowed = urlBorrow {
            found.url = borrowed.url; found.apiStyle = borrowed.style
        }
        found.format = "zip>" + found.format
        return found
    }

    private static func readPipeBounded(_ pipe: Pipe, maxBytes: Int, process: Process) throws -> Data {
        var out = Data()
        let handle = pipe.fileHandleForReading
        while true {
            let chunk = handle.readData(ofLength: 4096)
            if chunk.isEmpty { break }
            if out.count > maxBytes - chunk.count {
                process.terminate()
                throw ParseError.io("zip 目录过大,已中止")
            }
            out.append(chunk)
        }
        return out
    }

    private static func priority(ext e: String) -> Int {
        switch e {
        case "json": return 0
        case "env": return 1
        case "txt": return 2
        case "toml", "yaml", "yml", "conf", "ini": return 3
        case "md": return 4
        default: return 9
        }
    }

    // MARK: - heuristics

    static public func stripPasteNoise(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "`", with: "")
        t = t.replacingOccurrences(of: #"^```[A-Za-z0-9]*\s*\n"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\n```[A-Za-z0-9]*\s*$"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\n```[A-Za-z0-9]*\s*\n"#, with: "\n", options: .regularExpression)
        let lines = t.components(separatedBy: "\n")
        return lines.map { line -> String in
            var l = line
            l = l.replacingOccurrences(of: #"^\s*(?:•|·|◦|\*)\s+"#, with: "", options: .regularExpression)
            l = l.replacingOccurrences(of: #"^\s*-\s+"#, with: "", options: .regularExpression)
            l = l.replacingOccurrences(of: #"^\s*\d+[,.]\s*"#, with: "", options: .regularExpression)
            return l
        }.joined(separator: "\n")
    }

    static public func normalizeFullWidth(_ s: String) -> String {
        let map: [Character: Character] = [
            "：": ":", "（": "(", "）": ")",
            "，": ",", "、": ",", "；": ";",
            "　": " ", "＝": "=", "。": "."
        ]
        return String(s.map { map[$0] ?? $0 })
    }

    static func stripCJK(_ s: String) -> String {
        String(s.unicodeScalars.filter {
            !(0x3400...0x9FFF).contains($0.value) && !(0xF900...0xFAFF).contains($0.value)
        })
    }

    static func isPureBase64(_ s: String) -> Bool {
        let compact = s.filter { !$0.isWhitespace }
        guard compact.count >= 16 else { return false }
        return compact.range(of: #"^[A-Za-z0-9+/_-]+={0,2}$"#, options: .regularExpression) != nil
    }

    static func base64DecodeLoose(_ s: String) -> Data? {
        var t = s.filter { !$0.isWhitespace }
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t, options: [.ignoreUnknownCharacters])
    }

    /// 带点模型名(o3.5 / k2.5 / glm-5.2):恰好一个点、末段全数字、首段含字母。
    /// 真域名的末段(TLD)永远是字母(com/ai/net),IPv4 是多段点分——两者都不满足本式,
    /// 故可作「家族词外的点分模型名」的通用判别,不依赖家族白名单。
    static func isDottedVersionModel(_ s: String) -> Bool {
        let segs = s.split(separator: ".", omittingEmptySubsequences: false)
        guard segs.count == 2, let last = segs.last, !last.isEmpty else { return false }
        guard last.allSatisfy({ $0.isNumber }) else { return false }
        return segs[0].contains(where: { $0.isLetter })
    }

    public static func looksLikeURL(_ s: String) -> Bool {
        let l = stripCJK(s).lowercased()
        guard !l.contains(where: { $0.isWhitespace }) else { return false }
        if l.hasPrefix("https://") || l.hasPrefix("http://") {
            return URL(string: l)?.host?.isEmpty == false
        }
        // 裸域名可带端口与路径(tokenhub.icu/v1、gw.example.com:8317/v1):
        // 取第一个 "/" 前的 host[:port] 段做裸域名判定。host 段必须本身像域名
        // (至少一个点):z-ai/glm-5.3 这类斜杠模型名(host 无点)不能被误判成 URL;
        // 家族排除用「词+[-或数字]」:qwen3.8-flash / gpt5.2-mini 这类带点模型名
        // 形如 hostname,若只排除「词-」会被当 URL 抢走,classify 里 URL 优先于模型,
        // 手贴模型名就丢了(真实事故:s2api.top 的 qwen3.8-flash)。
        // 再用 isDottedVersionModel 兜住 o3.5/k2.5:家族词(o3/k2)已吃掉首位数字,
        // 「词+[-\d]」不命中其后紧跟的点,靠末段全数字判回模型,否则 URL 抢占丢模型。
        // (真实事故:tokenhub.icu/v1 因 /v1 路径不在 hostname 字符集内被漏判,
        // 新 key 被拿去测历史旧 URL → 401)
        var hostPart = l
        if let slash = l.firstIndex(of: "/") {
            hostPart = String(l[..<slash])
        }
        var host = hostPart
        if let colon = host.firstIndex(of: ":") {
            let port = String(host[colon...].dropFirst())
            guard let p = Int(port), (1...65535).contains(p) else { return false }
            host = String(host[..<colon])
        }
        guard !host.isEmpty,
              regexMatch(host, #"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$"#),
              !host.contains(".."),
              !isDottedVersionModel(host),
              !regexMatch(host, modelFamilyPrefixPattern)
        else { return false }
        // 末段必须是字母 TLD:真域名的最后一段永远是字母(com/cn/top,以及 .technology
        // .international 这类长后缀——IANA 最长 24),而 JWT(三段 base64url,末段是
        // 43/86 位且必含数字)形状上正好过上面的 hostname 正则,会被当裸域名抢走
        // → key 永远识别不出来(真实反馈:天翼云 EAI 开放平台的 Bearer 就是 JWT)。
        // 纯数字各段放行:那是 IPv4 裸主机(1.2.2.8)
        let labels = host.split(separator: ".")
        if !labels.allSatisfy({ seg in seg.allSatisfy({ $0.isNumber }) }) {
            guard let last = labels.last, last.count >= 2, last.count <= 24,
                  last.allSatisfy({ $0.isLetter }) else { return false }
        }
        // 整串(补 scheme)必须能构成合法 URL 且 host 正确:覆盖裸域名、
        // 裸域名:端口、裸域名/路径 三种形态
        return URL(string: "https://" + l)?.host?.isEmpty == false
    }

    /// 宽松的「这个 token 像是想给 URL」判定,专用于 Core.add 的兜底防呆:
    /// 解析器没认出 URL、输入里却残留带点 host 段的 token 时,静默复用上次记录
    /// 会把新 key 拿去测旧 URL。比 looksLikeURL 松(无家族词/点分版本排除),
    /// 靠「host 含点 + TLD 纯字母」区分模型名:glm-5.3-free / qwen3.8-flash 的
    /// 末段带 -数字、o3.5 的末段纯数字,都不满足;key/JWT(含点)显式排除
    public static func firstDomainLikeToken(_ raw: String) -> String? {
        for token in raw.split(whereSeparator: { $0.isNewline || $0 == " " || $0 == "\t" }) {
            let t = stripCJK(String(token))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'[],;()"))
                .trimmingCharacters(in: .whitespaces)
            guard t.contains("."), !looksLikeKey(t) else { continue }
            let host = t.split(separator: "/").first.map(String.init) ?? t
            let hostNoPort = host.split(separator: ":").first.map(String.init) ?? host
            guard hostNoPort.contains("."),
                  hostNoPort.range(of: #"^[a-z0-9][a-z0-9.-]*[a-z0-9]$"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil
            else { continue }
            let labels = hostNoPort.split(separator: ".")
            if let last = labels.last, last.count >= 2, last.count <= 24,
               last.allSatisfy({ $0.isLetter }) {
                return t
            }
        }
        return nil
    }

    /// Inspect the selected original URL before stripping its endpoint path.
    static func apiStyle(for raw: String) -> String? {
        guard normalizeURL(raw) != nil else { return nil }
        var value = stripQuotes(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
        if let index = value.firstIndex(where: { $0 == "?" || $0 == "#" }) { value = String(value[..<index]) }
        value = value.replacingOccurrences(of: #"\([A-Za-z0-9 _-]*\)$"#, with: "", options: .regularExpression)
        if value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix("/responses") { return "responses" }
        if value.hasSuffix("/messages") { return "anthropic" }
        if value.hasSuffix("/chat/completions") { return "openai" }
        return nil
    }

    static func normalizeURL(_ raw: String) -> String? {
        var value = stripQuotes(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }) else { return nil }
        if !value.contains("://") { value = "https://" + value }
        if let schemeRange = value.range(of: "://") {
            let after = value[schemeRange.upperBound...]
            let hostEnd = after.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? after.endIndex
            let host = String(after[..<hostEnd])
            if let ascii = toASCIIHost(host), ascii != host {
                value = String(value[..<schemeRange.lowerBound]) + "://" + ascii + String(after[hostEnd...])
            }
        }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false
        else { return nil }
        // 去 query/fragment 与尾部括号注释,再剥完整接口路径 → base URL
        if let qi = value.firstIndex(of: "?") { value = String(value[..<qi]) }
        if let fi = value.firstIndex(of: "#") { value = String(value[..<fi]) }
        value = value.replacingOccurrences(of: #"\([A-Za-z0-9 _-]*\)$"#, with: "", options: .regularExpression)
        if let r = value.range(of: #"/(?:chat/completions|messages|responses|models)/?$"#, options: .regularExpression) {
            value = String(value[..<r.lowerBound])
        }
        if value.hasSuffix("/") { value = String(value.dropLast()) }
        guard !value.isEmpty else { return nil }
        return value
    }

    static func toASCIIHost(_ host: String) -> String? {
        var out: [String] = []
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            let s = String(label)
            if s.unicodeScalars.allSatisfy({ $0.value < 128 }) {
                out.append(s)
            } else if let p = punycodeEncode(s) {
                out.append("xn--" + p)
            } else {
                return nil
            }
        }
        return out.isEmpty ? nil : out.joined(separator: ".")
    }

    static func punycodeEncode(_ input: String) -> String? {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        let initialBias = 72, initialN = 128
        let scalars = Array(input.unicodeScalars)
        guard !scalars.isEmpty else { return nil }
        // DNS 标签上限 63 字节,编码后也不会超过约 255。超长输入只可能来自
        // 恶意粘贴的「URL」:算法是 O(n²)(每轮遍历全部标量),一万字符就是上亿次
        // 运算,足以让导入卡住数十秒。直接拒绝。
        guard scalars.count <= 255 else { return nil }
        var output = ""
        var n = initialN
        var delta = 0
        var bias = initialBias
        var h = 0
        var b = 0
        for s in scalars where s.value < 128 {
            output.unicodeScalars.append(s)
            b += 1
        }
        h = b
        if b > 0 { output += "-" }
        func adapt(_ dd: Int, _ numPoints: Int, _ firstTime: Bool) -> Int {
            var d = dd
            d = firstTime ? d / damp : d / 2
            d += d / numPoints
            var k = 0
            while d > ((base - tMin) * tMax) / 2 {
                d /= (base - tMin)
                k += base
            }
            return k + (base - tMin + 1) * d / (d + skew)
        }
        while h < scalars.count {
            var m = Int.max
            for s in scalars where s.value >= n && s.value < m { m = Int(s.value) }
            guard m != Int.max else { return nil }
            delta += (m - n) * (h + 1)
            n = m
            for s in scalars {
                let c = Int(s.value)
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                        if q < t { break }
                        output.unicodeScalars.append(digitToChar(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.unicodeScalars.append(digitToChar(q))
                    bias = adapt(delta, h + 1, h == b)
                    delta = 0
                    h += 1
                }
            }
            delta += 1
            n += 1
        }
        return output
    }

    private static func digitToChar(_ d: Int) -> UnicodeScalar {
        if d < 26 { return UnicodeScalar(d + 97)! }
        return UnicodeScalar(d - 26 + 48)!
    }

    /// JWT 形态令牌(天翼云 EAI 等开放平台直接拿 3 段 JWT 当 Bearer key,实测 278 字符,
    /// 超通用 256 上限就被判「不是 key」)。只按结构放行:三段非空 base64url + 头部解出
    /// 带 alg 的 JSON。不做「长度够长就算」的放宽 —— 证书、私钥、大段 base64 都不满足本式
    static func looksLikeJWT(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 48, t.count <= 4096 else { return false }
        let segs = t.split(separator: ".", omittingEmptySubsequences: false)
        guard segs.count == 3 else { return false }
        let b64url = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        for seg in segs {
            guard !seg.isEmpty, seg.unicodeScalars.allSatisfy({ b64url.contains($0) }) else { return false }
        }
        guard let data = base64DecodeLoose(String(segs[0])),
              let header = String(data: data, encoding: .utf8) else { return false }
        let compact = header.replacingOccurrences(of: " ", with: "")
        guard compact.hasPrefix("{"), compact.contains("\"alg\":") else { return false }
        return compact.contains("\"typ\"") || compact.contains("\"kid\"")
    }

    static func looksLikeKey(_ s: String) -> Bool {
        let t = stripCJK(s).trimmingCharacters(in: .whitespaces)
        if looksLikeJWT(t) { return true }
        // 已知前缀的 key 门槛降到 8(sk-114514 等短 key 是真实存在的);
        // 无前缀的仍需 ≥16 防误判普通单词
        let hasKnownPrefix = regexMatch(t, #"^(sk|ak|key|pk|cr|sp|dk|bk|rk|fk|tk|xk|wk|zk|gk|vk|nk|mk|hk|csk|gsk|sk-or|sk-ant|sk_tr|cfut|nvapi|ms)[-_]"#, [.caseInsensitive])
        let minLen = hasKnownPrefix ? 8 : 16
        guard t.count >= minLen, t.count <= 256 else { return false }
        guard regexMatch(t, #"^[\x21-\x7E]+$"#) else { return false }
        if t.contains(":") { return false }
        if hasKnownPrefix {
            return true
        }
        if t.count >= 28,
           regexMatch(t, #"^[A-Za-z0-9_\-./=]+$"#),
           !(regexMatch(t, #"^[0-9a-fA-F]+$"#) && decodeKeyIfHex(t) == nil),
           !regexMatch(t.lowercased(), keyExcludeFamiliesPattern) {
            return true
        }
        return false
    }

    public static func looksLikeModel(_ s: String) -> Bool {
        if s.contains(where: { $0.isWhitespace }) { return false }
        if s.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) { return false }
        if s.count < 2 || s.count > 80 { return false }
        guard s.contains(where: { $0.isLetter }) else { return false }
        if s.contains(where: { $0 == "$" || $0 == "！" || $0 == "？" || $0 == "!" || $0 == "?" }) { return false }
        let l = s.lowercased()
        if l.trimmingCharacters(in: CharacterSet(charactersIn: "()[]:")) == "base64" { return false }
        if regexMatch(l, #"(rmb|usd|cny|yuan|元|块|钱包|余额)"#) { return false }
        // 带点的「纯主机名字符」默认当域名排除,但家族模型名(qwen3.8-flash /
        // gpt5.2-mini 等「家族词+数字」新版命名)与点分版本名(o3.5 / k2.5)必须放行:
        // 前者靠「词+[-或数字]」前缀,后者末段全数字、真域名末段(TLD)恒为字母。
        // 词后紧跟点的真域名(qwen.example.com)仍被排除
        if s.contains("."), regexMatch(s, #"^[a-z0-9][a-z0-9.-]*$"#, [.caseInsensitive]),
           !isDottedVersionModel(l),
           !regexMatch(s, modelFamilyPrefixPattern)
        { return false }
        if regexMatch(l, modelFamiliesPattern) { return true }
        // \d 是 ASCII 数字(ICU 默认):用 isNumber 会把 ½/٣ 等也算进来,语义不等价
        if l.contains(where: { $0.isASCII && $0.isNumber }) { return true }
        if regexMatch(l, #"v\d"#) { return true }
        return false
    }

    /// 家族词表(单一事实源):looksLikeModel / looksLikeURL 的排除式共用同一份,
    /// 避免两处改不同步导致模型名被当域名抢走(或反之)
    private static let modelFamiliesPattern =
        "claude|gpt|gemini|glm|kimi|qwen|deepseek|grok|opus|sonnet|haiku|mistral|llama|minimax|mimo|longcat|codex|o[134]|k2"
    /// looksLikeKey 的排除式:不含 o[134]/k2 —— 那两个短模式无词边界,
    /// 会在长随机令牌里误命中(如 …o3…),把合法 key 判成模型名而拒收。
    /// 保持与历史行为逐字一致。
    private static let keyExcludeFamiliesPattern =
        "claude|gpt|gemini|glm|kimi|qwen|deepseek|grok|opus|sonnet|haiku|mistral|llama|minimax|mimo|longcat|codex"
    /// 「家族词 + 数字/连字符」前缀:qwen3.8 / gpt-4o / o3.5 这类带点或带数字的模型名
    private static let modelFamilyPrefixPattern =
        #"^(?:gpt|claude|gemini|glm|kimi|qwen|deepseek|grok|opus|sonnet|haiku|mistral|llama|minimax|mimo|longcat|codex|o[134])[-\d]"#

    static public func isAnyTLS(_ s: String) -> Bool {
        s.lowercased().hasPrefix("anytls://")
    }

    static public func isProxyURL(_ s: String) -> Bool {
        let l = s.lowercased()
        return l.hasPrefix("anytls://") || l.hasPrefix("vless://") || l.hasPrefix("vmess://")
            || l.hasPrefix("ss://") || l.hasPrefix("trojan://") || l.hasPrefix("hysteria2://")
            || l.hasPrefix("hy2://") || l.hasPrefix("socks5://")
    }

    public static func parseProxyURL(_ url: String) -> ClashProxy? {
        let l = url.lowercased()
        if l.hasPrefix("anytls://") { return parseAnyTLS(url) }
        if l.hasPrefix("vless://") || l.hasPrefix("vmess://")
            || l.hasPrefix("ss://") || l.hasPrefix("trojan://")
            || l.hasPrefix("hysteria2://") || l.hasPrefix("hy2://") {
            return parseGenericProxy(url)
        }
        return nil
    }

    private static func parseGenericProxy(_ url: String) -> ClashProxy? {
        guard let scheme = url.split(separator: ":").first.map(String.init),
              let schemeEnd = url.firstIndex(of: ":") else { return nil }
        let rest = String(url[url.index(after: schemeEnd)...]).dropFirst(2)
        let type = String(scheme)
        guard let at = rest.firstIndex(of: "@") else { return nil }
        let uuid = String(rest[..<at])
        guard !uuid.isEmpty else { return nil }
        let afterAt = String(rest[rest.index(after: at)...])
        guard let hash = afterAt.firstIndex(of: "#") else { return nil }
        let hostPort = String(afterAt[..<hash])
        let nameRaw = String(afterAt[afterAt.index(after: hash)...])
        let name = nameRaw.removingPercentEncoding ?? nameRaw
        guard let colon = hostPort.firstIndex(of: ":") else { return nil }
        let host = String(hostPort[..<colon])
        guard !host.isEmpty else { return nil }
        let portStr = String(hostPort[hostPort.index(after: colon)...])
        let qmIdx = portStr.firstIndex(of: "?")
        let port = Int(qmIdx.map { String(portStr[..<$0]) } ?? portStr) ?? 0
        guard port > 0, port <= 65535 else { return nil }
        var sni = host
        if let qm = qmIdx {
            let query = String(portStr[portStr.index(after: qm)...])
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2, kv[0] == "sni" || kv[0] == "peer" { sni = kv[1] }
            }
        }
        return ClashProxy(name: name.isEmpty ? "\(host):\(port)" : name, type: type, server: host, port: port, uuid: uuid, sni: sni)
    }

    static public func parseAnyTLS(_ url: String) -> ClashProxy? {
        guard isAnyTLS(url) else { return nil }
        let s = String(url.dropFirst("anytls://".count))
        guard let at = s.firstIndex(of: "@") else { return nil }
        let uuid = String(s[..<at])
        let afterAt = String(s[s.index(after: at)...])
        guard let hash = afterAt.firstIndex(of: "#") else { return nil }
        let hostPort = String(afterAt[..<hash])
        let nameRaw = String(afterAt[afterAt.index(after: hash)...])
        let name = nameRaw.removingPercentEncoding ?? nameRaw
        guard let colon = hostPort.firstIndex(of: ":") else { return nil }
        let host = String(hostPort[..<colon])
        let portAndQuery = String(hostPort[hostPort.index(after: colon)...])
        guard let qm = portAndQuery.firstIndex(of: "?") else { return nil }
        guard let port = Int(portAndQuery[..<qm]), port > 0, port <= 65535 else { return nil }
        guard !host.isEmpty, !uuid.isEmpty else { return nil }
        let query = String(portAndQuery[portAndQuery.index(after: qm)...])
        var sni = host
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 {
                if kv[0] == "sni" { sni = kv[1] }
            }
        }
        return ClashProxy(name: name.isEmpty ? "\(host):\(port)" : name, server: host, port: port, uuid: uuid, sni: sni)
    }
}
