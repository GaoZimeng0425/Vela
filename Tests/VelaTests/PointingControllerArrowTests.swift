import CoreGraphics
import Session
import Testing
import TestWaits
@testable import Vela

@MainActor
@Suite("PointingController 箭头与按下时刻", .timeLimit(.minutes(5)))
struct PointingControllerArrowTests {
    @Test("箭头:两端随这一处交出去,带按下那一刻的时间;要查元素,所以登记批号")
    func arrowCarriesBothEndsAndTime() async {
        let surface = PointingControllerTests.Surface()
        var begun: [UInt64] = []
        let from = CGPoint(x: 10, y: 10), to = CGPoint(x: 200, y: 10)
        let end = PointingDestination(point: to, target: nil)
        let controller = PointingController(surface: surface, keys: PointingControllerTests.Keys(), resolver: .init(
            begin: { begun.append($0) }, drop: { _ in },
            resolve: { _, _ in ResolvedPointing(targets: [ResolvedTarget(element: nil, anchor: from)], destination: end) }),
        clock: { 42 })
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.arrow)
        surface.onGestureBegan?()
        surface.onGesture?(.arrow(from: from, to: to))
        let inputs = await controller.finish(owner: 1)
        #expect(inputs == [PointingInput(tool: .arrow, point: from, target: nil, destination: end, at: 42)])
        #expect(begun == [1])
    }
}
