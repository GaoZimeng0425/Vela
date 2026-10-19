import Foundation
import Testing
@testable import Permissions

/// 工单验收:deepLink 锚点字符串 + 路由(注入假 opener,不真开系统设置)。
struct PermissionDeepLinkTests {

    @Test func anchorStrings() {
        #expect(PermissionDeepLink.anchor(for: .screenRecording)
                == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        #expect(PermissionDeepLink.anchor(for: .deviceControl)
                == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        #expect(PermissionDeepLink.anchor(for: .microphone)
                == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        #expect(PermissionDeepLink.anchor(for: .globeKeyHint)
                == "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }

    @Test func urlsResolveToExactAnchor() {
        for item in PermissionItem.allCases {
            #expect(PermissionDeepLink.url(for: item)?.absoluteString == PermissionDeepLink.anchor(for: item))
        }
    }

    @MainActor
    @Test(arguments: PermissionItem.allCases)
    func deepLinkRoutesExactURLForEachItem(item: PermissionItem) {
        let script = Script()
        let center = PermissionCenter(detectors: .uniform(.ok), opener: { url in script.open(url) })

        #expect(center.deepLink(to: item) == true)
        #expect(script.recordedURLs.map(\.absoluteString) == [PermissionDeepLink.anchor(for: item)])
    }

    @MainActor
    @Test func deepLinkPropagatesOpenerResult() {
        let script = Script()
        script.scriptReturns([true, false])
        let center = PermissionCenter(detectors: .uniform(.ok), opener: { url in script.open(url) })

        #expect(center.deepLink(to: .screenRecording) == true)
        #expect(center.deepLink(to: .microphone) == false)
        #expect(script.recordedURLs.count == 2)
    }
}
