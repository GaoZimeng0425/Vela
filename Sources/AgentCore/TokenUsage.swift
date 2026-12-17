import Foundation

/// 接口回报的一次请求的用量(ADR-0026 第 3 节)。
/// **口径写死**:输入含命中缓存的那部分——缓存是输入里的一部分,不是另加的;合计 = 输入 + 输出。
/// 另有一种口径把没命中的与命中的分开记,加起来才是计费输入;两种差一倍,与别家对照时别混。
/// 哪一项接口没回报就是 nil,不编
public struct TokenUsage: Sendable, Equatable, Codable {
    public let input: Int
    public let output: Int
    /// 输入里命中缓存的部分
    public let cachedInput: Int?
    /// 输出里是思考的部分
    public let reasoningOutput: Int?
    public let total: Int

    public init(input: Int, output: Int, cachedInput: Int? = nil, reasoningOutput: Int? = nil, total: Int? = nil) {
        self.input = input
        self.output = output
        self.cachedInput = cachedInput
        self.reasoningOutput = reasoningOutput
        self.total = total ?? input + output
    }

    private enum CodingKeys: String, CodingKey { case input, output, cachedInput, reasoningOutput, total }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        input = try container.decode(Int.self, forKey: .input)
        output = try container.decode(Int.self, forKey: .output)
        cachedInput = try container.decodeIfPresent(Int.self, forKey: .cachedInput)
        reasoningOutput = try container.decodeIfPresent(Int.self, forKey: .reasoningOutput)
        // 合计是后加的字段:没有就按输入加输出算,与回报的口径一样
        total = try container.decodeIfPresent(Int.self, forKey: .total) ?? input + output
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(input, forKey: .input)
        try container.encode(output, forKey: .output)
        try container.encodeIfPresent(cachedInput, forKey: .cachedInput)
        try container.encodeIfPresent(reasoningOutput, forKey: .reasoningOutput)
        try container.encode(total, forKey: .total)
    }

    /// 输入里命中缓存的占比;没回报缓存为 nil
    public var cachedFraction: Double? {
        guard let cachedInput else { return nil }
        return input > 0 ? Double(cachedInput) / Double(input) : 0
    }

    /// 累加(一次运行里各条回复的用量合计,任务卡那一行用它)。可选的两项有一边没回报,合计里也不算——不编
    public func adding(_ other: TokenUsage) -> TokenUsage {
        TokenUsage(input: input + other.input, output: output + other.output,
                   cachedInput: cachedInput.flatMap { mine in other.cachedInput.map { mine + $0 } },
                   reasoningOutput: reasoningOutput.flatMap { mine in other.reasoningOutput.map { mine + $0 } })
    }

    /// 合计;一条都没有为 nil
    public static func sum(_ usages: [TokenUsage]) -> TokenUsage? {
        usages.dropFirst().reduce(usages.first) { $0?.adding($1) }
    }
}
