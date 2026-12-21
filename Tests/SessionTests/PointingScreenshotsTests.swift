import Foundation
import Testing
@testable import Session

/// 指点截的区域图(ADR-0019 P3)从手势到观察的最后一跳:放进来、下一次观察取走即清。
/// 图不落盘、不进消息事件——只在这个小槽里等传感器
@MainActor
@Suite("PointingScreenshots", .timeLimit(.minutes(1)))
struct PointingScreenshotsTests {
    @Test("空槽取出来是 nil;放进来取一次即清")
    func takeOnce() {
        let shots = PointingScreenshots()
        #expect(shots.take() == nil)
        let jpeg = Data([1, 2, 3])
        shots.publish(jpeg)
        #expect(shots.take() == jpeg)
        #expect(shots.take() == nil)  // 用一次即清:下一次观察不再带
    }

    @Test("再放一张换掉旧的:观察只带得下一张,交最后截的")
    func republishReplaces() {
        let shots = PointingScreenshots()
        shots.publish(Data([1]))
        shots.publish(Data([2]))
        #expect(shots.take() == Data([2]))
    }
}
