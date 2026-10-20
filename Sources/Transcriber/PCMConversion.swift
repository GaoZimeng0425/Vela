import AVFoundation

/// 采样率/格式换算(spec §4.4:换算放本模块,消费者不关心)。
/// 模块内规范格式 = **16kHz 单声道 Float32**(与 AudioIn `RecordingSession` 约定一致);
/// SpeechAnalyzer 期望格式若不同,在引擎内二次转换。
enum PCM {
    static let canonicalSampleRate: Double = 16_000

    /// 规范格式:16k / 1ch / Float32(non-interleaved)。
    static func canonicalFormat() -> AVAudioFormat {
        // standardFormat 即 Float32 deinterleaved;输入 tap/文件读取均能覆盖到该格式
        AVAudioFormat(standardFormatWithSampleRate: canonicalSampleRate, channels: 1)!
    }

    /// 串行使用的转换器包装。SDK 签名(AVAudioConverter.h):
    ///   - (nullable instancetype)initWithFromFormat:toFormat:error:  → AVAudioConverter(from:to:) throws / Optional
    ///   - convertToBuffer:error:withInputFromBlock:                  → convert(to:error:withInputFrom:)
    ///     (convert(to:from:) 不做采样率转换:48k → 16k 抛 -50,故实时路径只能用 input block 形式)
    /// AVAudioConverter 本身 @unchecked Sendable(swiftinterface 声明),但仍须串行调用——
    /// tap 回调由 AVAudioEngine 单线程顺序派发,本类型即表达该串行契约。
    final class SerialConverter: @unchecked Sendable {
        private let converter: AVAudioConverter
        let outputFormat: AVAudioFormat

        init?(from: AVAudioFormat, to: AVAudioFormat) {
            guard let converter = AVAudioConverter(from: from, to: to) else { return nil }
            self.converter = converter
            self.outputFormat = to
        }

        /// 转换一个缓冲;返回目标格式下的新缓冲(空帧/失败返回 nil)。
        func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            let ratio = outputFormat.sampleRate / input.format.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * max(ratio, 1)) + 64)
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                return nil
            }
            // 按转换器每次请求的帧数切片供给,整块用完报 .noDataNow(不是 .endOfStream):
            // 一次塞整块时超出请求的部分会被截掉;.noDataNow 让重采样器状态跨 tap 块连续
            var offset: AVAudioFrameCount = 0
            var conversionError: NSError?
            _ = converter.convert(to: output, error: &conversionError) { requested, status in
                let count = min(requested, input.frameLength - offset)
                guard count > 0, let piece = PCM.slice(input, from: offset, count: count) else {
                    status.pointee = .noDataNow
                    return nil
                }
                offset += count
                status.pointee = .haveData
                return piece
            }
            guard conversionError == nil, output.frameLength > 0 else { return nil }
            return output
        }

        /// 便捷:直接出 Float 数组(单声道)。
        func floats(from input: AVAudioPCMBuffer) -> [Float]? {
            guard let out = convert(input) else { return nil }
            return PCM.floats(from: out)
        }
    }

    /// 取单声道 Float32 缓冲的采样(若多声道,取第 0 声道)。
    static func floats(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// 取 [offset, offset+count) 帧的拷贝(Float32 非交错,全部声道)。
    static func slice(_ buffer: AVAudioPCMBuffer, from offset: AVAudioFrameCount, count: AVAudioFrameCount) -> AVAudioPCMBuffer? {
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

    /// 由 Float 数组构造指定格式的单声道缓冲。
    static func buffer(from floats: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !floats.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(floats.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        floats.withUnsafeBufferPointer { src in
            _ = src.baseAddress.map { memcpy(channel, $0, floats.count * MemoryLayout<Float>.size) }
        }
        buffer.frameLength = AVAudioFrameCount(floats.count)
        return buffer
    }

    /// 整段重采样(16k 规范化;一次性,非实时路径)。
    static func resample(_ floats: [Float], from sourceRate: Double, to targetRate: Double = canonicalSampleRate) -> [Float] {
        guard sourceRate != targetRate, sourceRate > 0, !floats.isEmpty,
              let srcFormat = AVAudioFormat(standardFormatWithSampleRate: sourceRate, channels: 1),
              let input = buffer(from: floats, format: srcFormat) else { return floats }
        let dstFormat = AVAudioFormat(standardFormatWithSampleRate: targetRate, channels: 1)!
        guard let converter = SerialConverter(from: srcFormat, to: dstFormat) else { return floats }
        return converter.floats(from: input) ?? floats
    }

    /// 读 wav/caf 等音频文件并规范化为 16k 单声道 Float32(selftest 用)。
    static func readCanonicalPCM(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TranscriberError.speechEngineFailed(underlying: "cannot allocate read buffer for \(url.path)")
        }
        try file.read(into: raw)
        guard let mono = downmixToMono(raw) else { return [] }
        let floats = PCM.floats(from: mono)
        return resample(floats, from: mono.format.sampleRate)
    }

    /// 处理格式若是多声道,先并成单声道(取均值);Float32 单声道直接返回。
    private static func downmixToMono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1) else { return nil }
        if buffer.format == format { return buffer }
        guard let converter = SerialConverter(from: buffer.format, to: format) else { return nil }
        return converter.convert(buffer)
    }
}
