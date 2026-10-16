import Foundation

/// 拼接纯逻辑(I3 分层):累积已换算的 16k 单声道采样块,stop 时取走整段。
/// 无引擎、无锁;单测直接注入假 PCM 块验证顺序与完整性。
/// 线程安全由 AudioEngineSource 的锁保证(本类型只在被锁保护处使用)。
struct PCMAssembler {
    private(set) var samples: [Float] = []
    private(set) var appendedBlocks = 0

    /// 追加一个 tap 块换算后的采样
    mutating func append(_ block: [Float]) {
        samples.append(contentsOf: block)
        appendedBlocks += 1
    }

    /// 取走整段并复位(会话可重入的基础:下次 start 从空段重新累积)
    mutating func takeAll() -> [Float] {
        defer { samples.removeAll(keepingCapacity: true); appendedBlocks = 0 }
        return samples
    }
}
