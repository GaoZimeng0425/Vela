import Foundation
import GRPCCore
import SwiftProtobuf
import Testing

/// 跨端对账夹具的共用录制件(ADR-0036 第 4–6 步的三个录制测试共用):事件收集箱、流收尾状态的读法、
/// 契约消息的两种写法、写盘与逐步比对。只管录:场景怎么摆、手机怎么算各测试自带(照各自的契约注释)。
enum RemoteFixtureRecording {
    /// Tests/VelaTests/本文件 → 仓库根
    static let repoRoot = URL(fileURLWithPath: #filePath) // feat-test 读:proto/
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: - 流的收尾

    /// 流收尾的状态
    struct StreamEnd: Equatable, Sendable {
        var code: String
        var reason: String
    }

    /// gRPC 状态码的名字(按数值;与语言无关)
    static let codeNames: [Int: String] = [
        1: "CANCELLED", 2: "UNKNOWN", 3: "INVALID_ARGUMENT", 4: "DEADLINE_EXCEEDED", 5: "NOT_FOUND",
        6: "ALREADY_EXISTS", 7: "PERMISSION_DENIED", 8: "RESOURCE_EXHAUSTED", 9: "FAILED_PRECONDITION",
        10: "ABORTED", 11: "OUT_OF_RANGE", 12: "UNIMPLEMENTED", 13: "INTERNAL", 14: "UNAVAILABLE",
        15: "DATA_LOSS", 16: "UNAUTHENTICATED",
    ]

    /// 收尾的状态:码按数值写成 gRPC 的名字;reason 取 ErrorInfo 里的(如 stream_cancelled)
    static func end(of error: RPCError) -> StreamEnd {
        var reason = String(error.message.prefix(while: { $0 != ":" }))
        if let status = try? error.unpackGoogleRPCStatus(),
           let info = status.details.compactMap(\.errorInfo).first {
            reason = info.reason
        }
        return StreamEnd(code: codeNames[error.code.rawValue] ?? "UNKNOWN(\(error.code.rawValue))", reason: reason)
    }

    /// 一元调用要带的鉴权(测试令牌写死的字符串)
    static func metadata(_ token: String) -> Metadata {
        var metadata = Metadata()
        metadata.addString(token, forKey: "authorization")
        return metadata
    }

    /// 一元调用的选项:快败的截止时间
    static var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        return options
    }

    // MARK: - 事件收集箱

    /// 事件收集箱(流的转发闭包往里放,测试在主线程上读)
    final class EventBox<Event: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Event] = []

        func append(_ event: Event) {
            lock.withLock { stored.append(event) }
        }

        var count: Int { lock.withLock { stored.count } }

        /// 收到的全部
        var events: [Event] { lock.withLock { stored } }
    }

    // MARK: - 消息的两种写法

    /// 契约消息 → JSON 对象树(经 proto3 JSON 文本,给人看的)
    static func object<M: SwiftProtobuf.Message>(_ message: M) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(message.jsonString().utf8))
    }

    /// 契约消息 → 序列化后的 base64(Android 端读这一份)
    static func base64<M: SwiftProtobuf.Message>(_ message: M) throws -> String {
        try message.serializedData().base64EncodedString()
    }

    // MARK: - 写盘与逐步比对

    /// 写盘或与夹具比对。写盘模式(`envKey` 在环境里):整棵树 prettyPrinted + sortedKeys、末尾一个换行,
    /// 写进仓库根下的 `fixturePath`。比对模式:先比顶层标量(除 `steps` 外逐个),再按步逐条比
    /// (每步整棵按 sortedKeys 序列化后比字节),先报出对不上的那一步。
    static func writeOrCompare(_ fresh: [String: Any], fixturePath: String, envKey: String) throws {
        let url = repoRoot.appendingPathComponent(fixturePath)
        if ProcessInfo.processInfo.environment[envKey] != nil {
            let data = try JSONSerialization.data(withJSONObject: fresh, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (data + Data("\n".utf8)).write(to: url)
            return
        }

        guard let recorded = try? Data(contentsOf: url) else {
            Issue.record("夹具文件还没有(\(fixturePath)):带 \(envKey)=1 重跑本测试生成")
            return
        }
        let recordedTree = try #require(
            try JSONSerialization.jsonObject(with: recorded) as? [String: Any], "夹具文件的顶层应是一个对象")
        for key in fresh.keys.sorted() where key != "steps" {
            #expect(Self.scalar(fresh[key], equals: recordedTree[key]), "顶层「\(key)」与夹具不一致")
        }
        let freshSteps = try #require(fresh["steps"] as? [[String: Any]], "夹具的 steps 应是对象数组")
        let recordedSteps = try #require(recordedTree["steps"] as? [[String: Any]], "夹具文件的 steps 应是对象数组")
        #expect(freshSteps.count == recordedSteps.count, "步数变了:\(recordedSteps.count) → \(freshSteps.count)")
        for (index, pair) in zip(freshSteps, recordedSteps).enumerated() {
            let freshData = try JSONSerialization.data(withJSONObject: pair.0, options: .sortedKeys)
            let recordedData = try JSONSerialization.data(withJSONObject: pair.1, options: .sortedKeys)
            if freshData != recordedData {
                let note = (pair.0["note"] as? String) ?? ""
                Issue.record("""
                第 \(index + 1) 步与夹具不一致(\(note)):Mac 端的行为有意变了,\
                就带 \(envKey)=1 重跑本测试重录
                """)
            }
        }
    }

    /// 顶层标量的相等(Int / String / Bool 直接比,数组与对象按 sortedKeys 序列化后比字节)
    private static func scalar(_ mine: Any?, equals theirs: Any?) -> Bool {
        switch (mine, theirs) {
        case (let a as Int, let b as Int): return a == b
        case (let a as String, let b as String): return a == b
        case (let a as Bool, let b as Bool): return a == b
        case (let a as [Any], let b as [Any]):
            return (try? JSONSerialization.data(withJSONObject: a, options: .sortedKeys))
                == (try? JSONSerialization.data(withJSONObject: b, options: .sortedKeys))
        case (let a as [String: Any], let b as [String: Any]):
            return (try? JSONSerialization.data(withJSONObject: a, options: .sortedKeys))
                == (try? JSONSerialization.data(withJSONObject: b, options: .sortedKeys))
        case (is NSNull, is NSNull): return true
        default: return false
        }
    }
}
