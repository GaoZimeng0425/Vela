import CoreGraphics
import Testing
@testable import ScreenContext

/// 坐标点击实际接到哪个应用(点击工具与门控共用同一处)
@Suite("坐标点击的落点")
struct ClickLandingTests {
    @Test("没要前台且目标在后台:目标;要了前台:工具只肯点目标自己的窗口,还是目标;目标就在前台:看那一点上是谁")
    func clickPID() {
        let point = CGPoint(x: 1, y: 1)
        func pid(front wantsForeground: Bool, landing: pid_t?, owner: pid_t?) -> pid_t? {
            CoordinateOwnership.clickPID(at: point, wantsForeground: wantsForeground, landing: landing,
                                         frontmost: 10, ownerPID: { _ in owner })
        }
        #expect(pid(front: false, landing: 20, owner: 30) == 20)
        #expect(pid(front: true, landing: 20, owner: 30) == 20) // 盖在上面的是别人:工具会拒绝,不会点给它
        #expect(pid(front: false, landing: 10, owner: 30) == 30)
        #expect(pid(front: false, landing: nil, owner: nil) == 10)
    }
}
