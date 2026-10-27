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

    /// 回归(用户真机报告:听写在 Electron/微信里出现两段不同文字 + 夹带剪贴板旧内容)。
    /// 流式上屏每段增量都走粘贴;上一次粘贴的延迟恢复若落在下一次「写剪贴板 → ⌘V」之间,
    /// ⌘V 粘出的就是用户原来的剪贴板,账本又按增量记,终稿删不干净。
    /// 时序按生产配方的比例缩小:恢复延迟 < 写入后等待。
    @Test func consecutivePastes_neverPasteRestoredClipboard_andRestoreOriginalOnce() async {
        let original = [PasteboardEntry(type: "public.utf8-plain-text", data: Data("用户原来的剪贴板".utf8))]
        let system = MockAXSystem(appInfo: .init(pid: 9, bundleID: "com.tencent.xinWeChat", chromiumFramework: false),
                                  focused: nil)
        let pasteboard = MockPasteboard(initial: original)
        let poster = MockEventPoster()
        poster.pasteSource = pasteboard
        let timing = PasteTiming(writeSettleMs: 30, pasteSettleMs: 1, restoreDelayMs: 10, refocusSettleMs: 1)
        let injector = TextInjector(system: system, pasteboard: pasteboard, poster: poster, timing: timing)
        injector.captureTarget()

        for delta in ["把这个", "删掉", "吧"] {
            #expect(await injector.inject(delta) == .injectedPaste)
        }

        #expect(poster.pastedTexts == ["把这个", "删掉", "吧"])
        #expect(await waitUntilRestore(pasteboard))
        #expect(pasteboard.currentEntries == original)  // 最终还原成用户原来的剪贴板,而不是某段中间文字
        #expect(pasteboard.snapshotCount == 1)  // 一轮连续粘贴只暂存一次原件
        #expect(pasteboard.restoreCount == 1)
    }

    @Test func pastesFartherApartThanRestoreDelay_restoreThenResnapshot() async {
        let original = [PasteboardEntry(type: "public.utf8-plain-text", data: Data("原件".utf8))]
        let pasteboard = MockPasteboard(initial: original)
        let injector = TextInjector(
            system: MockAXSystem(appInfo: .init(pid: 9, bundleID: "app", chromiumFramework: false), focused: nil),
            pasteboard: pasteboard, poster: MockEventPoster(), timing: .fast)
        injector.captureTarget()

        _ = await injector.inject("一")
        #expect(await waitUntilRestore(pasteboard))
        _ = await injector.inject("二")
        let deadline = Date().addingTimeInterval(3)
        while pasteboard.restoreCount < 2, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }

        #expect(pasteboard.snapshotCount == 2)
        #expect(pasteboard.restoreCount == 2)
        #expect(pasteboard.currentEntries == original)
    }

    @Test func userCopiesDuringDictation_userContentWins() async {
        let pasteboard = MockPasteboard()
        let poster = MockEventPoster()
        poster.pasteSource = pasteboard
        let timing = PasteTiming(writeSettleMs: 1, pasteSettleMs: 1, restoreDelayMs: 200, refocusSettleMs: 1)
        let injector = TextInjector(
            system: MockAXSystem(appInfo: .init(pid: 9, bundleID: "app", chromiumFramework: false), focused: nil),
            pasteboard: pasteboard, poster: poster, timing: timing)
        injector.captureTarget()

        _ = await injector.inject("前半句")
        pasteboard.userCopies("用户刚复制的")      // 还原之前用户自己复制
        _ = await injector.inject("后半句")         // 下一段粘贴:以用户新内容为原件
        #expect(poster.pastedTexts == ["前半句", "后半句"])
        #expect(await waitUntilRestore(pasteboard))
        #expect(pasteboard.currentText == "用户刚复制的")

        _ = await injector.inject("再来一句")
        try? await Task.sleep(for: .milliseconds(20))
        pasteboard.userCopies("最后复制的")          // 最后一次粘贴之后复制:不还原,用户内容为准
        try? await Task.sleep(for: .milliseconds(400))  // 远超 200ms 还原延迟:还原任务已跑过并主动跳过
        #expect(pasteboard.currentText == "最后复制的")
        #expect(pasteboard.restoreCount == 1)  // 只有第一轮那次还原
    }
}

