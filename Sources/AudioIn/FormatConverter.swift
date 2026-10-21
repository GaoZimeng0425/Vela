import AVFoundation
import Foundation

/// 规范目标格式:16kHz / Float32 / 单声道(spec §4.3)。
/// ADR-0005 的两个下游消费者(SpeechAnalyzer 流式 + whisper 终稿)都吃这个格式。
enum AudioTarget {
    static let sampleRate: Double = 16_000
}

/// 格式换算纯逻辑(I3 分层):硬件输入格式 → 16k/Float32/单声道。
/// 可注入任意两格式做单测(合成 buffer,不碰硬件);真引擎薄层不单测。
/// AVAudioConverter 实例跨 tap 回调复用(保持重采样器状态连续);
/// 锁仅为防御非串行调用,tap 回调本身串行到达。
final class FormatConverter: @unchecked Sendable {
    private let lock = NSLock()
    private let underlying: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private let inputFormat: AVAudioFormat
    /// 输入已是 16k/Float32/非交错单声道时走零拷贝直通
    private let passthrough: Bool

    init?(inputFormat: AVAudioFormat) {
        // 无输入设备/非法硬件格式:sampleRate 或声道数为 0(macOS 无 AVAudioSession,
        // 拔掉唯一输入设备时 inputFormat 会出现这种形态)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { return nil }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioTarget.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return nil }
        guard let converter = AVAudioConverter(from: inputFormat, to: target) else { return nil }

        self.inputFormat = inputFormat
        self.targetFormat = target
        self.underlying = converter
        self.passthrough = inputFormat.sampleRate == AudioTarget.sampleRate
            && inputFormat.channelCount == 1
            && inputFormat.commonFormat == .pcmFormatFloat32
            && !inputFormat.isInterleaved
    }

    /// 换算一个 tap 块为目标格式采样。失败/空块返回空数组,绝不抛——中断要求不崩(I3)。
    /// 注意:重采样器会保留少量尾部样本来填下个块(末尾损失 ≤ 数毫秒,对语音可接受)。
    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard buffer.frameLength > 0 else { return [] }

        if passthrough {
            guard let channels = buffer.floatChannelData else { return [] }
            return Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
        }

        // 输出容量按帧率比上取整加余量
        let ratio = AudioTarget.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return [] }

        // 按转换器每次请求的帧数切片供给,整块用完报 .noDataNow(工单 21,与
        // Transcriber 的 PCM.SerialConverter 同一写法):一次塞整块时,超出单次
        // 请求的部分会被截掉(48k 下 4800 帧的块只消费 4096,丢约 15%)
        var offset: AVAudioFrameCount = 0
        var conversionError: NSError?
        _ = underlying.convert(to: out, error: &conversionError) { requested, status in
            let count = min(requested, buffer.frameLength - offset)
            guard count > 0, let piece = Self.slice(buffer, from: offset, count: count) else {
                status.pointee = .noDataNow
                return nil
            }
            offset += count
            status.pointee = .haveData
            return piece
        }
        guard conversionError == nil, out.frameLength > 0, let channels = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channels[0], count: Int(out.frameLength)))
    }

    /// 取 [offset, offset+count) 帧的拷贝(Float32 非交错,全部声道)。
    private static func slice(
        _ buffer: AVAudioPCMBuffer, from offset: AVAudioFrameCount, count: AVAudioFrameCount
    ) -> AVAudioPCMBuffer? {
        guard offset + count <= buffer.frameLength,
              let source = buffer.floatChannelData,
              let piece = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: count),
              let target = piece.floatChannelData else { return nil }
        for channel in 0..<Int(buffer.format.channelCount) {
            memcpy(target[channel], source[channel] + Int(offset), Int(count) * MemoryLayout<Float>.size)
        }
        piece.frameLength = count
        return piece
    }
}
