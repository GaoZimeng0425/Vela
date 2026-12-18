import Testing
@testable import StatusSurface

/// 系统开了「减少动态效果」时,AppKit 那侧的动效时长归零(DESIGN.md「动效」);浮窗的淡出走这里。
/// 测试会改全局的开关,所以串行跑;以后再写碰这个开关的测试,并进这一条或这个套件
@MainActor
@Suite("减少动态效果", .serialized, .timeLimit(.minutes(1)))
struct ReducedMotionTests {
    @Test("开着:动效的时长归零;关着:时长照旧")
    func durationCollapsesWhenOn() {
        let original = ReducedMotion.isOn
        defer { ReducedMotion.isOn = original }
        ReducedMotion.isOn = { true }
        #expect(ReducedMotion.duration(0.35) == 0)
        #expect(ReducedMotion.duration(0) == 0)
        ReducedMotion.isOn = { false }
        #expect(ReducedMotion.duration(0.35) == 0.35)
    }
}
