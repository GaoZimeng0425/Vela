import Testing
@testable import Transcriber

/// 麦克风电平:RMS → dBFS → 0…1。
@Suite("AudioLevelMeter", .timeLimit(.minutes(1)))
struct AudioLevelMeterTests {
    @Test("静音为 0,满幅为 1,中间单调")
    func normalization() {
        #expect(AudioLevelMeter.normalizedLevel([]) == 0)
        #expect(AudioLevelMeter.normalizedLevel([0, 0, 0]) == 0)
        #expect(AudioLevelMeter.normalizedLevel([1, -1, 1]) == 1)
        let quiet = AudioLevelMeter.normalizedLevel([Float](repeating: 0.01, count: 100))
        let loud = AudioLevelMeter.normalizedLevel([Float](repeating: 0.2, count: 100))
        #expect(quiet > 0 && quiet < loud && loud < 1)
    }

    @Test("记录与归零")
    func recordAndReset() {
        let meter = AudioLevelMeter()
        meter.record([0.5, -0.5])
        #expect(meter.level > 0)
        meter.reset()
        #expect(meter.level == 0)
    }
}
