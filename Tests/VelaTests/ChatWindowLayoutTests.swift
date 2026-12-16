import AppKit
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 对话窗口的层叠(ADR-0021 第 8 条):消息列表铺满整张卡片,顶栏与输入卡片浮在它上面。
/// SwiftUI 的滚动视图在宿主视图层级里找不到,滚动位置也没法从外面读,所以离屏渲染出图、同一次运行里两两对比:
/// 不比具体颜色(字体与系统版本会变),只比「这一带与空列表时一不一样」。
@MainActor
@Suite("对话窗口层叠", .timeLimit(.minutes(2)))
struct ChatWindowLayoutTests {
    private let short = NSSize(width: 440, height: 580)
    private let tall = NSSize(width: 440, height: 900)

    private func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    /// 你来我往的一段对话。不放带动画的件(进行中、转圈的工具调用):出图要等画面停下来
    private func conversation(messageCount: Int) -> ChatFeed {
        let feed = ChatFeed()
        feed.messages = (0..<messageCount).map { index in
            let kind: ChatFeed.Kind = index % 2 == 0 ? .user("第 \(index) 句", .text) : .assistant("第 \(index) 句的回复。")
            return .init(id: 1000 + index, kind: kind, mark: nil)  // id 从大数起,不与公开接口从 0 起的 id 撞号
        }
        return feed
    }

    @Test("消息列表铺到顶栏底下:长对话滚过之后,顶栏那一带有消息")
    func listRunsUnderHeader() async throws {
        let scrolled = try await render(feed: conversation(messageCount: 30), size: short)
        let atTop = try await render(feed: conversation(messageCount: 2), size: tall)
        #expect(differingPixels(scrolled, atTop, rows: 0..<60) > 0)
    }

    @Test("内容不满一屏:第一条从顶栏下面开始,顶栏底下是空的")
    func shortContentStartsBelowHeader() async throws {
        let brief = try await render(feed: conversation(messageCount: 2), size: tall)
        let empty = try await render(feed: ChatFeed(), size: tall)
        #expect(differingPixels(brief, empty, rows: 0..<60) == 0)
    }

    @Test("自动滚到底:最后一条停在输入卡片上方,卡片底下没有消息")
    func lastMessageClearsComposer() async throws {
        let scrolled = try await render(feed: conversation(messageCount: 30), size: short)
        let empty = try await render(feed: ChatFeed(), size: short)
        // 输入卡片下半截的背后与空列表时一模一样;紧挨卡片上方那一带有消息(不是列表空着)
        #expect(differingPixels(scrolled, empty, rows: 520..<580) == 0)
        #expect(differingPixels(scrolled, empty, rows: 400..<460) > 0)
    }

    // MARK: - 出图与比对

    private struct NoImage: Error {}

    /// 一帧离屏渲染:图留给比对用,原始像素用来判断画面停没停
    @MainActor
    private final class Frame {
        let image: NSBitmapImageRep
        let bytes: Data

        init(_ host: NSView) throws {
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds), let data = image.bitmapData else {
                throw NoImage()
            }
            host.cacheDisplay(in: host.bounds, to: image)
            self.image = image
            bytes = Data(bytes: data, count: image.bytesPerRow * image.pixelsHigh)
        }

        func differs(from other: Frame, rows: Range<CGFloat>) -> Int {
            let scale = CGFloat(image.pixelsWide) / image.size.width
            let pixel = image.bitsPerPixel / 8
            let inset = Int(16 * scale)  // 左右各去掉 16 点:避开滚动条
            var count = 0
            for y in Int(rows.lowerBound * scale)..<Int(rows.upperBound * scale) {
                for x in stride(from: inset, to: image.pixelsWide - inset, by: 2) {
                    let offset = y * image.bytesPerRow + x * pixel
                    if bytes[offset..<offset + pixel] != other.bytes[offset..<offset + pixel] { count += 1 }
                }
            }
            return count
        }
    }

    /// 按真实窗口的配置建窗(不上屏),等画面连着两帧一样再返回
    private func render(feed: ChatFeed, size: NSSize) async throws -> Frame {
        let defaults = UserDefaults(suiteName: "vela.tests.chatLayout.\(UUID().uuidString)")!
        let controller = ChatWindowController(feed: feed, voice: makeVoice(), pinDefaults: defaults) { _ in }
        let window = controller.makeWindow()
        defer { window.close() }
        window.setContentSize(size)
        let host = window.contentView!
        var frame = try Frame(host)
        for _ in 0..<20 {  // 最多再等 6 秒
            try await Task.sleep(for: .seconds(0.3))
            let next = try Frame(host)
            if next.bytes == frame.bytes { return next }
            frame = next
        }
        return frame
    }

    private func differingPixels(_ a: Frame, _ b: Frame, rows: Range<CGFloat>) -> Int {
        a.differs(from: b, rows: rows)
    }
}
