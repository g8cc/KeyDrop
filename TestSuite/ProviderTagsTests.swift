import Foundation
import KeyDropCore

enum ProviderTagsTests {
    static func run(_ h: Harness) {
        h.runSuite("Provider tags: compatible persistence, search, and stale updates") { t in
            let env = try TestEnv("provider-tags")
            defer { env.cleanup() }

            let store = HistoryStore()
            var entry = HistoryTests.entry("provider-tags", ts: 1)
            entry.tags = ["疑似数据窃取", "  暂不信任 ", "疑似数据窃取", ""]
            try store.append(entry)

            let saved = store.find(idPrefix: entry.id)
            t.equal(saved?.tags, ["疑似数据窃取", "暂不信任"], "标签按顺序去重并去除空白")

            let encoded = try JSONEncoder().encode(saved!)
            let decoded = try JSONDecoder().decode(HistoryEntry.self, from: encoded)
            t.equal(decoded.tags, saved!.tags, "标签可编码/解码")

            let searched = HistorySections([saved!], query: "暂不信任")
            t.equal(searched.all.map(\.id), [entry.id], "标签参与 Provider 搜索")

            let stale = saved!
            _ = try store.setTags(id: entry.id, tags: ["风险"])
            var probeSnapshot = stale
            probeSnapshot.health = "ok"
            probeSnapshot.healthAt = 42
            try store.update(probeSnapshot)
            t.equal(store.find(idPrefix: entry.id)?.tags, ["风险"], "旧探测快照更新不会覆盖新标签")

            var bulkSnapshot = store.find(idPrefix: entry.id)!
            bulkSnapshot.tags = ["过期快照"]
            bulkSnapshot.health = "err"
            try store.updateAll([bulkSnapshot])
            t.equal(store.find(idPrefix: entry.id)?.tags, ["风险"], "批量探测/同步快照不会覆盖标签")

            _ = try store.setTags(id: entry.id, tags: [])
            t.equal(store.find(idPrefix: entry.id)?.tags, [], "可清空标签")

            let diskStore = HistoryStore()
            t.equal(diskStore.find(idPrefix: entry.id)?.tags, [], "标签落盘后新账本实例可读取")
        }

        h.runSuite("Provider tags: old ledger without tags remains readable") { t in
            let env = try TestEnv("provider-tags-legacy")
            defer { env.cleanup() }
            var entry = HistoryTests.entry("provider-tags-legacy", ts: 1)
            entry.raw = "fixture-legacy"
            let data = try JSONEncoder().encode(entry)
            let json = String(decoding: data, as: UTF8.self)
            t.expect(!json.contains("\"tags\":"), "空标签不污染旧账本格式")
            let decoded = try JSONDecoder().decode(HistoryEntry.self, from: data)
            t.equal(decoded.tags, [], "缺少 tags 字段按空数组兼容")
        }
    }
}
