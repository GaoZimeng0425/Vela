import Foundation

/// 给人看的 token 数(ADR-0026 第 3 节):标题栏「上下文 24K/1M · 缓存命中 88%」、任务卡的「token …」那一行共用一种写法。
/// 一百万以上记 M,一千以上记 K,四舍五入到一位小数、整数不带小数(24K、2.8K、1M);不满一千原样写。
/// 全应用只留这一种写法:对齐时标题栏的样例是 K / M,任务卡的样例是「万」,实施评审(2026-12-17)定成统一用 K / M——
/// 与模型窗口的习惯写法(128K、1M)一致。要换写法只改这一处
public enum TokenCount {
    public static func short(_ tokens: Int) -> String {
        guard tokens >= 1_000 else { return "\(tokens)" }
        let millions = (Double(tokens) / 100_000).rounded() / 10
        if millions >= 1 { return trimmed(millions, unit: "M") }
        return trimmed((Double(tokens) / 100).rounded() / 10, unit: "K")
    }

    private static func trimmed(_ value: Double, unit: String) -> String {
        value == value.rounded() ? "\(Int(value))\(unit)" : "\(value)\(unit)"
    }
}
