import Foundation
import Synchronization

/// 麦克风实时音量(0…1),给界面画波形用。
/// 录音 tap 线程写、界面主线程按帧读:只存最近一块的电平,不排队、不回调。
public final class AudioLevelMeter: Sendable {
    /// 应用唯一的麦克风电平表(转写引擎写入,对话窗口波形读取)
    public static let microphone = AudioLevelMeter()

    private let current = Mutex<Float>(0)

    /// 静音底线(dBFS):低于它视为 0
    static let floorDB: Float = -50

    public init() {}

    /// 当前电平,0 = 安静,1 = 满幅。
    public var level: Float { current.withLock { $0 } }

    /// 记一块采样:RMS 换成 dBFS,再线性映射到 0…1。
    public func record(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let value = Self.normalizedLevel(samples)
        current.withLock { $0 = value }
    }

    /// 停止录音时归零(下一次打开不显示上一轮残留)。
    public func reset() {
        current.withLock { $0 = 0 }
    }

    static func normalizedLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let meanSquare = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        guard meanSquare > 0 else { return 0 }
        let db = 10 * log10(meanSquare)
        return min(max((db - floorDB) / -floorDB, 0), 1)
    }
}
