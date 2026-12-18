import AVFoundation
import Foundation
import Testing
@testable import Transcriber

/// 实时收音的格式换算:输入节点原生格式 → 16k 规范格式。
/// 回归:原生采样率 ≠ 16k(MacBook 麦克风 48k;默认输出是高采样率 DAC 时 inputNode 报 352.8k)
/// 时每块都换算失败,实时路径零采样、无任何部分结果。
@Suite("PCM.SerialConverter", .timeLimit(.minutes(1)))
struct PCMConversionTests {
    /// 合成 0.1s 的 440Hz 正弦单声道块(非零内容,能看出是否真的换算了)。
    private func sineBuffer(sampleRate: Double) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let frames = Int(sampleRate / 10)
        let samples = (0..<frames).map { Float(sin(2 * Double.pi * 440 * Double($0) / sampleRate)) * 0.5 }
        return try #require(PCM.buffer(from: samples, format: format))
    }

    @Test("非 16k 原生采样率:换算出非空 16k 采样,帧数按比例", arguments: [48_000.0, 352_800.0])
    func resamplesToCanonical(sampleRate: Double) throws {
        let input = try sineBuffer(sampleRate: sampleRate)
        let converter = try #require(PCM.SerialConverter(from: input.format, to: PCM.canonicalFormat()))

        let floats = try #require(converter.floats(from: input))

        // 重采样器会留少量尾部样本给下一块,只要求量级对(0.1s ≈ 1600 帧)
        #expect(floats.count > 1_000 && floats.count <= 1_664)
        #expect(floats.contains { abs($0) > 0.1 })
    }

    @Test("跨块复用:连续多块每块都有输出(实时 tap 的用法)")
    func streamsAcrossBuffers() throws {
        let input = try sineBuffer(sampleRate: 48_000)
        let converter = try #require(PCM.SerialConverter(from: input.format, to: PCM.canonicalFormat()))

        let total = (0..<5).compactMap { _ in converter.floats(from: input) }.map(\.count).reduce(0, +)

        #expect(total > 7_000 && total <= 8_064)
    }

    @Test("整段重采样:48k → 16k 真的变短(不再原样返回)")
    func resampleWholeClip() {
        let samples = [Float](repeating: 0.25, count: 48_000)
        #expect(abs(PCM.resample(samples, from: 48_000).count - 16_000) < 200)
    }
}
