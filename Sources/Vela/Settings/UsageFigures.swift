import Foundation
import Session

/// 走势里的一层
enum UsageLayer: String, CaseIterable, Identifiable {
    case dialogue = "对话"
    case task = "任务"
    /// 写摘要、看图这类不经过回复的请求
    case other = "其他"

    var id: String { rawValue }

    init(_ use: UsageRow.Use) {
        switch use {
        case .dialogue: self = .dialogue
        case .task: self = .task
        case .summary, .vision, .dream: self = .other
        }
    }
}

/// 「用量」页的全部数字,从每日账折出来(ADR-0071)。只算不画
struct UsageFigures {
    struct Day: Identifiable {
        let date: Date
        let layers: [UsageLayer: UsageTally]
        let tally: UsageTally

        var id: Date { date }

        func total(_ layer: UsageLayer) -> Int { layers[layer]?.total ?? 0 }
    }

    struct Model: Identifiable {
        let name: String
        let tally: UsageTally

        var id: String { name }
    }

    /// 横条最多几个,再多的合成「其他」
    static let modelLimit = 6

    /// 旧 → 新,最后一天是今天
    let days: [Day]
    /// 今天折算成全天,与昨天比;昨天没有数为 nil
    let todayChange: Double?
    /// 与上一段同样长的比;上一段没有数为 nil
    let totalChange: Double?
    let tally: UsageTally
    let models: [Model]
    /// 有数的用途,「其他」没有就不出
    let layers: [UsageLayer]

    var today: Int { days.last?.tally.total ?? 0 }
    var average: Int { tally.total / max(days.count, 1) }
    var peak: Int { days.map(\.tally.total).max() ?? 0 }

    init(rows: [UsageRow], span: Int, now: Date = Date(), calendar: Calendar = .current) {
        let byDay = Dictionary(grouping: rows, by: \.day)
        let start = calendar.startOfDay(for: now)
        // 往前两段:后一段给人看,前一段只拿来比
        let all = (0..<span * 2).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: start) }.map { date in
            let rows = byDay[UsageRow.day(of: date, in: calendar.timeZone)] ?? []
            return Day(date: date, layers: Dictionary(rows.map { (UsageLayer($0.use), $0.tally) }, uniquingKeysWith: +),
                       tally: rows.map(\.tally).reduce(.zero, +))
        }
        let shown = Array(all.suffix(span))
        days = shown
        tally = shown.map(\.tally).reduce(.zero, +)
        // 账要早到上一段的头一天才比:只有零星一两天的数,比出来是假的几倍
        let first = all.first.map { UsageRow.day(of: $0.date, in: calendar.timeZone) } ?? ""
        let hasFullBase = rows.contains { $0.day <= first }
        totalChange = hasFullBase ? Self.change(Double(tally.total), from: all.prefix(span).reduce(0) { $0 + $1.tally.total }) : nil

        // 今天还没过完,按已过的时间折成全天;不足 6 小时按 6 小时,免得清早放大得离谱
        let passed = max(now.timeIntervalSince(start), 6 * 3600) / 86_400
        todayChange = Self.change(Double(shown.last?.tally.total ?? 0) / min(passed, 1), from: all.dropLast().last?.tally.total ?? 0)

        models = Self.models(in: shown.flatMap { byDay[UsageRow.day(of: $0.date, in: calendar.timeZone)] ?? [] })
        layers = UsageLayer.allCases.filter { layer in layer != .other || shown.contains { $0.total(.other) > 0 } }
    }

    private static func change(_ value: Double, from base: Int) -> Double? {
        base > 0 ? (value - Double(base)) / Double(base) : nil
    }

    private static func models(in rows: [UsageRow]) -> [Model] {
        let sorted = Dictionary(rows.map { ($0.model.isEmpty ? "没记模型名" : $0.model, $0.tally) }, uniquingKeysWith: +)
            .map { Model(name: $0.key, tally: $0.value) }
            .sorted { ($0.tally.total, $1.name) > ($1.tally.total, $0.name) }
        guard sorted.count > modelLimit else { return sorted }
        let rest = sorted.dropFirst(modelLimit - 1).map(\.tally).reduce(.zero, +)
        return sorted.prefix(modelLimit - 1) + [Model(name: "其他", tally: rest)]
    }
}
