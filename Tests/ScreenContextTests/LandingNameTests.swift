import AgentCore
import Foundation
import Testing
@testable import ScreenContext

/// 放行卡与规则 id 用的落点应用名;认不出目标时绝不回落到用户的前台应用
@Suite("落点应用名", .timeLimit(.minutes(1)))
struct LandingNameTests {
    private let user = FrontmostApp(pid: 9, localizedName: nil, bundleID: "com.example.nameless")
    private var target: ActionTarget { ActionTarget(recent: { user }, running: { _ in user }) }

    @Test("没有本地化名时退回 bundleID")
    func bundleIDFallback() {
        #expect(target.landingName == "com.example.nameless")
    }

    @Test("目标未知:解析不出应用,不回落到最近在前台的那个")
    func unknownNeverFallsBack() {
        let task = TaskTarget()
        task.noteUnknown(name: "Ghost")
        TaskTarget.$current.withValue(task) {
            #expect(target.resolve().app == nil)
            #expect(target.bundleID == nil)
        }
    }
}
