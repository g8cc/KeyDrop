import Foundation

/// GUI / CLI 共用的模型过滤:前缀命中优先,各组保持目录原有顺序。
public enum ModelSearch {
    public static func filter(_ models: [String], query: String) -> [String] {
        guard !query.isEmpty else { return models }
        let query = query.lowercased()
        var prefixes: [String] = []
        var otherMatches: [String] = []
        for model in models {
            let normalized = model.lowercased()
            if normalized.hasPrefix(query) {
                prefixes.append(model)
            } else if normalized.contains(query) {
                otherMatches.append(model)
            }
        }
        return prefixes + otherMatches
    }
}
