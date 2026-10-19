import AppKit
@preconcurrency import ApplicationServices
import Testing
@testable import TextInjector

/// 剪贴板恢复策略:注入前暂存全类型,注入完成后异步延迟恢复;
/// 写入带 nspasteboard.org 隐私标记。
@Suite(.serialized)
struct PasteboardRestoreTests {

    @Test func pastePath_snapshotsThenRestoresOriginalContents() async {
        let initial = [
            PasteboardEntry(type: "public.utf8-plain-text", data: Data("旧文本".utf8)),
            PasteboardEntry(type: "public.tiff", data: Data([0x49, 0x49, 0x2A, 0x00])),
        ]
        let system = MockAXSystem(appInfo: .init(pid: 7, bundleID: "app", chromiumFramework: false),
                                  focused: nil) // 无 AX → 直走 paste
        let pasteboard = MockPasteboard(initial: initial)
        let poster = MockEventPoster()
        let injector = TextInjector(system: system, pasteboard: pasteboard,
                                    poster: poster, timing: .fast)
        injector.captureTarget()

        let outcome = await injector.inject("新文本")

        #expect(outcome == .injectedPaste)
        #expect(pasteboard.snapshotCount == 1) // 注入前暂存
        #expect(pasteboard.writeCalls == ["新文本"])

        // 恢复是异步延迟的(避免与 ⌘V 消费竞态),轮询等它落地
        let restoredInTime = await waitUntilRestore(pasteboard)
        #expect(restoredInTime)
        #expect(pasteboard.restored.count == 1)
        #expect(pasteboard.restored.first?.entries == initial) // 原内容原样回来
        #expect(pasteboard.currentEntries == initial)
    }

    @Test func writeCarriesConcealedMarkers() async {
        let (injector, _, _, pasteboard, _) = makeInjector(element: nil)
        injector.captureTarget()

        _ = await injector.inject("隐私")

        #expect(pasteboard.lastDeclaredTypes.contains(PasteboardMarkers.concealed))
        #expect(pasteboard.lastDeclaredTypes.contains(PasteboardMarkers.transient))
        #expect(pasteboard.lastDeclaredTypes.contains(NSPasteboard.PasteboardType.string.rawValue))
    }

    @Test func axSuccess_neverTouchesPasteboard() async {
        let (injector, _, _, pasteboard, _) = makeInjector()
        injector.captureTarget()

        _ = await injector.inject("直接写")

        #expect(pasteboard.snapshotCount == 0)
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(pasteboard.restoreCount == 0)
    }

    @Test func secureField_zeroPasteboardPollution() async {
        let (injector, _, _, pasteboard, _) = makeInjector(
            element: MockAXElement(value: "", subrole: kAXSecureTextFieldSubrole))
        injector.captureTarget()

        _ = await injector.inject("密码")

        #expect(pasteboard.snapshotCount == 0)
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(pasteboard.restoreCount == 0)
    }

    @Test func pasteWriteFails_stillSchedulesRestore() async {
        // 真机上 writeConcealed 失败前可能已 clearContents —— 只要在 paste
        // 通道里动过剪贴板(快照已取),恢复就要兜底
        let (injector, _, _, pasteboard, _) = makeInjector(element: nil)
        pasteboard.writeShouldFail = true
        injector.captureTarget()

        let outcome = await injector.inject("x")

        #expect(outcome == .injectedKeystroke)
        #expect(pasteboard.snapshotCount == 1)
        let restoredInTime = await waitUntilRestore(pasteboard)
        #expect(restoredInTime)
    }

    @Test func emptyPasteboard_restoreJustClears() async {
        let system = MockAXSystem(appInfo: .init(pid: 8, bundleID: "app", chromiumFramework: false),
                                  focused: nil)
        let pasteboard = MockPasteboard(initial: [])
        let injector = TextInjector(system: system, pasteboard: pasteboard,
                                    poster: MockEventPoster(), timing: .fast)
        injector.captureTarget()

        _ = await injector.inject("注入到空剪贴板环境")

        let restoredInTime = await waitUntilRestore(pasteboard)
        #expect(restoredInTime)
        #expect(pasteboard.restored.first?.entries.isEmpty == true)
    }
}
