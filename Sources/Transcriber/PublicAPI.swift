/// Transcriber — 混合转写。spec §4.4;ADR-0005。
/// 真实现见工单 I4(SpeechAnalyzer 实时 + whisper.cpp 终稿)。
public struct PartialTranscript: Sendable, Equatable {
    public let text: String
    /// endAndFinalize 前的部分结果恒为 false
    public let isFinal: Bool
    public init(text: String, isFinal: Bool = false) {
        self.text = text
        self.isFinal = isFinal
    }
}

public protocol Transcribing: Sendable {
    /// 按住期间调用;松手前持续产出部分结果(终稿语义 = 整体替换部分结果)
    func begin() async throws -> AsyncStream<PartialTranscript>
    /// 松手调用:整段重解码出终稿(替换 begin 流的全部内容)。
    /// 契约:正常返回前,begin 返回的部分结果流**必须已终止**(消费方据此 join,而不是 cancel)。
    func endAndFinalize() async throws -> String
}

/// 占位实现(I0);I4 替换。
public final class NoopTranscriber: Transcribing {
    public init() {}
    public func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
    public func endAndFinalize() async throws -> String { "" }
}

/// 实时段转写模块种类(工单 23;工单 06 将升级为运行时配置)。
/// rawValue 兼容环境变量 `VELA_TRANSCRIBER_MODULE` 取值。
public enum TranscriberModuleKind: String, Sendable, Equatable {
    /// 通用转写(SpeechTranscriber + volatileResults/fastResults,M1/M2 现状)
    case generic
    /// 听写专用模块(DictationTranscriber:shortForm + 标点 + volatileResults + frequentFinalization)
    case dictation
}
