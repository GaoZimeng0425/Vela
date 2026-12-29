import AppKit
import ScreenContext
import Session
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 指向块与草稿批(ADR-0049):排在附件块前面、移除、截图缩略图、canSend 不因指向变亮、发送即清
@MainActor
@Suite("指向块与草稿批", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ComposerPointingInputTests {
    private final class Sent {
        var all: [(String, [InputAttachment], DraftPointingBatch?)] = []
    }

    /// 一扇接着草稿的窗;批号发号器注入成从 7 起
    private func withProbe(_ body: @MainActor (ChatWindowApprovalProbe, ChatInputModel, Sent) async throws -> Void) async throws {
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(onSend: { sent.all.append(($0, $1, $2)) },
                                              nextOwner: { 7 }) { probe in
            await probe.settles { probe.inputView != nil }
            try await body(probe, probe.controller.input, sent)
        }
    }

    /// 指一份认得出的元素;截图的那份带范围与图(测试侧的假图,不碰用户环境)
    private let 删除 = PointingInput(tool: .pin, point: CGPoint(x: 10, y: 20),
                                   target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"))
    private let 截图 = PointingInput(tool: .screenshot, point: CGPoint(x: 640, y: 400), target: nil,
                                   region: CGRect(x: 0, y: 0, width: 640, height: 400), imageJPEG: nil)

    @Test("指向块在附件块前面;移除一块后面的序号顶上来")
    func orderAndRemove() async throws {
        try await withProbe { probe, input, _ in
            let file = TestTempRoot.url.appendingPathComponent("周报.txt")
            input.attachments = [ComposerAttachment(attachment: .init(path: file.path, name: "周报.txt", kind: .file), origin: file.path)]
            input.addPointed(删除, ordinal: 1)
            input.addPointed(截图, ordinal: 2)
            await probe.settles {
                probe.item("第 1 处指向:button「删除」") != nil && probe.item("第 2 处指向:截图 640×400") != nil
            }
            // 排在附件块前面:指向块的移除键(块的右上角)在附件的移除键左边
            let first = try #require(probe.item("移除第 1 处指向"))
            let attachment = try #require(probe.item("移除 周报.txt"))
            #expect(first.frame.maxX <= attachment.frame.minX)
            try await probe.clickWhenReady("移除第 1 处指向")
            await probe.settles {
                input.pointed.count == 1 && probe.item("第 1 处指向:截图 640×400") != nil && probe.item("第 2 处指向") == nil
            }
        }
    }

    @Test("截图指向出缩略图(图解出来之前先占住那一块)")
    func screenshotThumbnail() async throws {
        try await withProbe { probe, input, _ in
            let jpeg = try AttachmentSandbox.image()
            input.addPointed(PointingInput(tool: .screenshot, point: .zero, target: nil,
                                           region: CGRect(x: 0, y: 0, width: 640, height: 400), imageJPEG: jpeg),
                             ordinal: 1)
            await probe.settles { input.pointed.first?.thumbnail != nil }
            #expect(probe.item("第 1 处指向:截图 640×400") != nil)
        }
    }

    @Test("canSend 不因指向变亮:只有指向没有字发不了;有字有指向能发,发出即清(与附件同口径)")
    func canSendAndClear() async throws {
        try await withProbe { probe, input, sent in
            input.beginPointingBatchIfNeeded() // 领号(发号器在 withProbe 注入成 7)
            input.addPointed(删除, ordinal: 1)
            await probe.settles { probe.item("第 1 处指向:button「删除」") != nil && probe.item("发送")?.isEnabled == false }
            let view = try #require(probe.inputView)
            probe.window.makeFirstResponder(view)
            view.insertText("把这个删了", replacementRange: NSRange(location: NSNotFound, length: 0))
            await probe.settles { probe.item("发送")?.isEnabled == true }
            view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await probe.settles { input.pointed.isEmpty && input.pointingOwner == nil && input.armedTool == nil }
            #expect(sent.all.count == 1)
            #expect(sent.all.first?.0 == "把这个删了")
            #expect(sent.all.first?.2?.owner == 7)
            #expect(sent.all.first?.2?.inputs == [删除])
        }
    }

    @Test("模型方法:号在第一次为草稿装填时领;没指向取不出批;清空归零")
    func batchAccessor() {
        var calls = 0
        let input = ChatInputModel(store: ChatWindowFixture.sandboxStore())
        input.nextPointingOwner = { calls += 1; return 9 }
        #expect(input.pointingBatch == nil)
        input.beginPointingBatchIfNeeded()
        input.beginPointingBatchIfNeeded() // 已有号不重领
        #expect(calls == 1 && input.pointingOwner == 9)
        #expect(input.pointingBatch == nil) // 有号没指向:还不是一批
        input.addPointed(删除, ordinal: 1)
        #expect(input.pointingBatch == DraftPointingBatch(owner: 9, inputs: [删除], imageNames: [""])) // 没图的名字是空串
        input.removePointed(input.pointed[0].id)
        #expect(input.pointingBatch == nil)
        input.addPointed(截图, ordinal: 2)
        input.clearPointing()
        #expect(input.pointingOwner == nil && input.pointed.isEmpty && !input.isPointingArmed)
    }

    // MARK: 指向的图随消息当附件(ADR-0049 第三轮真机反馈)

    /// 带真 JPEG 的一份指向(附件存盘要有解得开的画面)
    private func 带图指向(_ ordinal: Int) throws -> PointingInput {
        PointingInput(tool: .screenshot, point: .zero, target: nil,
                      region: CGRect(x: 0, y: 0, width: 640, height: 400), imageJPEG: try AttachmentSandbox.image(.jpeg))
    }

    @Test("带图的指向存成附件「指点N」:存进附件库,pointingBatch 的名字与指向对齐;发送时随附件发出(排在用户选的文件后,不占上限)")
    func pointingImageBecomesAttachment() async throws {
        try await withProbe { probe, input, sent in
            input.beginPointingBatchIfNeeded() // 号 7
            input.addPointed(try 带图指向(3), ordinal: 3)
            await probe.settles { input.pointed.first?.attachment != nil }
            let attachment = try #require(input.pointed.first?.attachment)
            #expect(attachment.name == "指点3.jpg") // 名字带屏上记号的序号
            #expect(FileManager.default.fileExists(atPath: attachment.path)) // 存进了附件库(沙盒根,TestTempRoot.url 下)
            #expect(input.pointingBatch?.imageNames == ["指点3.jpg"])
            // 发送:排在用户选的文件后面;指向的图不占用户附件的个数上限
            let file = TestTempRoot.url.appendingPathComponent("周报.txt")
            input.attachments = [ComposerAttachment(attachment: .init(path: file.path, name: "周报.txt", kind: .file), origin: file.path)]
            let view = try #require(probe.inputView)
            probe.window.makeFirstResponder(view)
            view.insertText("看这块", replacementRange: NSRange(location: NSNotFound, length: 0))
            view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await probe.settles { input.pointed.isEmpty && input.pointingOwner == nil }
            #expect(sent.all.count == 1)
            let names = sent.all.first?.1.map(\.name) ?? []
            #expect(names == ["周报.txt", "指点3.jpg"], "\(names)")
            #expect(sent.all.first?.2?.imageNames == ["指点3.jpg"])
            // 发出即清:存下的文件随消息走,这里不删(消息里的画面还指着它)
            #expect(FileManager.default.fileExists(atPath: attachment.path))
        }
    }

    @Test("撤掉带图的指向块:存下的那份文件一并删掉(照附件移除的口径)")
    func removingPointingDiscardsStoredFile() async throws {
        try await withProbe { probe, input, _ in
            input.beginPointingBatchIfNeeded()
            input.addPointed(try 带图指向(1), ordinal: 1)
            await probe.settles { input.pointed.first?.attachment != nil }
            let path = try #require(input.pointed.first?.attachment?.path)
            #expect(FileManager.default.fileExists(atPath: path))
            input.removePointed(input.pointed[0].id)
            await probe.settles { input.pointed.isEmpty }
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("存盘还没落定就把块撤掉:存好回来找不到块,那份文件当场删,附件目录里不留孤儿")
    func storeAfterRemovalDiscardsFile() async throws {
        let store = ChatWindowFixture.sandboxStore()
        let input = ChatInputModel(store: store)
        input.nextPointingOwner = { 7 }
        input.beginPointingBatchIfNeeded()
        input.addPointed(try 带图指向(1), ordinal: 1)
        input.removePointed(input.pointed[0].id) // 同一拍撤块:存盘还在后台跑,存好时块已不在
        // 存好的那份删掉:根目录还在(存盘建过)但空了;根没建过 = 根本没存成,也是红
        #expect(await TestWaits.untilOnMain {
            (try? FileManager.default.contentsOfDirectory(atPath: store.root.path))?.isEmpty == true
        })
    }

    @Test("指向块摘要(ADR-0050):选择器同图钉写角色「标签」,应用级写应用「名」、窗口级写窗口「标题」")
    func selectorChipSummary() {
        func summary(_ ref: String, _ role: String, _ label: String) -> String {
            PointingChip.summary(of: PointingInput(tool: .selector, point: .zero,
                                                   target: PointedElement(ref: ref, role: role, label: label, appName: "Safari")))
        }
        #expect(summary("e1", "AXButton", "登录") == "button「登录」")
        #expect(summary("e2", "AXApplication", "Safari") == "应用「Safari」")
        #expect(summary("e3", "AXWindow", "起始页") == "窗口「起始页」")
    }
}
