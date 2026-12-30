import ApplicationServices
import Foundation
import Testing
@testable import ScreenContext

/// 票 E1/E4:动作正确性——PerformAction 错误分档与密码框 value 门禁。
@Suite("动作正确性", .timeLimit(.minutes(5)))
struct ActionCorrectnessTests {
    // MARK: - E1 PerformAction 错误分档

    @Test("名单预查通过后:除 success 外任何错误码一律 uncertain(可能已执行,禁补坐标点击)")
    func performErrorMapping() {
        #expect(PressOutcome.from(performError: .success) == .pressed)
        // cua 实测(Finder #3835):app 执行了 press 仍返回这些错误码
        #expect(PressOutcome.from(performError: .failure) == .uncertain)
        #expect(PressOutcome.from(performError: .actionUnsupported) == .uncertain)
        #expect(PressOutcome.from(performError: .attributeUnsupported) == .uncertain)
        // 超时/应用忙:可能已入队
        #expect(PressOutcome.from(performError: .cannotComplete) == .uncertain)
        #expect(PressOutcome.from(performError: .illegalArgument) == .uncertain)
        #expect(PressOutcome.from(performError: .invalidUIElement) == .uncertain)
        #expect(PressOutcome.from(performError: .apiDisabled) == .uncertain)
    }

    // MARK: - E4 密码框判定(role 或 subrole 任一命中)

    @Test("网页/Electron 密码框常是 AXTextField + secure subrole,两种形态都要拦")
    func secureTextFieldDetection() {
        #expect(LiveAXReader.isSecureTextField(role: "AXSecureTextField", subrole: ""))
        #expect(LiveAXReader.isSecureTextField(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(LiveAXReader.isSecureTextField(role: "AXSecureTextField", subrole: "AXSecureTextField"))
        #expect(!LiveAXReader.isSecureTextField(role: "AXTextField", subrole: ""))
        #expect(!LiveAXReader.isSecureTextField(role: "AXButton", subrole: ""))
        #expect(!LiveAXReader.isSecureTextField(role: "", subrole: "AXButton"))
    }
}
