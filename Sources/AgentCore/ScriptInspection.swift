import Foundation

/// 一条命令要跑的脚本文件里踩中的高危,与没看完的部分(ADR-0025 第 9 节,2026-12-28)
public struct ScriptInspection: Sendable, Equatable {
    public struct Hit: Sendable, Equatable {
        /// 上卡用的路径:解析过软链接,家目录写成 `~`
        public let path: String
        public let line: Int
        public let risk: CommandRisk
        /// 那一行,密钥已换成引用;排在卡上放不下的那些行给空串
        public let text: String

        public init(path: String, line: Int, risk: CommandRisk, text: String) {
            self.path = path
            self.line = line
            self.risk = risk
            self.text = text
        }

        /// 卡上一行的键
        var row: String { "\(path)\0\(line)" }
    }

    /// 没提交或改过、又没能看完的脚本:按「看不清」问
    public struct Unread: Sendable, Hashable {
        public enum Why: Sendable, Hashable {
            /// 比归类的字节上限长
            case tooLong
            /// 一条命令要跑的脚本超过个数上限
            case tooMany
            /// 超长的行、超时、别的脚本把字节用完了
            case unfinished
            /// 交给解释器跑、却不是文本
            case binary
        }

        /// `tooMany` 说不出是哪一个,给 nil
        public let path: String?
        public let why: Why

        public init(path: String?, why: Why) {
            self.path = path
            self.why = why
        }
    }

    public let hits: [Hit]
    public let unread: [Unread]
    /// 读过的每个文件的路径与内容编号,连同没看完的那几项;放行后执行前比一遍。什么都没有是 nil
    public let fingerprint: String?

    public init(hits: [Hit] = [], unread: [Unread] = [], fingerprint: String? = nil) {
        self.hits = hits
        self.unread = unread
        self.fingerprint = fingerprint
    }

    public static let none = ScriptInspection()

    /// 卡上最多列几行,只有这几行的原文要过一遍密钥
    static let shownLines = 5

    /// 卡上列哪几行:先每一类各占一行,再按先后补满
    static func shownRows(_ hits: [Hit]) -> [String] {
        let firsts = CommandRisk.allCases.compactMap { risk in hits.first { $0.risk == risk }?.row }
        var chosen: [String] = []
        for row in firsts + hits.map(\.row) where chosen.count < shownLines && !chosen.contains(row) { chosen.append(row) }
        var order: [String] = []
        for hit in hits where chosen.contains(hit.row) && !order.contains(hit.row) { order.append(hit.row) }
        return order
    }
}

/// 读到的一个脚本文件
public struct ScriptFile: Sendable {
    /// 解析过软链接的真实路径
    public let path: String
    /// 开头那一段,归类只看它
    public let head: Data
    /// 整个文件多少字节
    public let size: Int
    /// 整个文件按 git 算的 blob 编号;太大没算的是 nil,一律当 agent 写的
    public let blobID: String?
    /// 内容换没换过看它:有编号的就是编号
    public let stamp: String

    public init(path: String, head: Data, blobID: String?, stamp: String? = nil, size: Int? = nil) {
        self.path = path
        self.head = head
        self.size = size ?? head.count
        self.blobID = blobID
        self.stamp = stamp ?? blobID ?? ""
    }
}
