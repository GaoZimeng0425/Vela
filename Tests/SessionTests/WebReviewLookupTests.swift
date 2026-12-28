import AgentCore
import Foundation
import Testing
@testable import Session
@testable import SessionCore

@Suite("出现过的网址:参数回显与定时")
struct WebReviewLookupTests {
    private func event(_ seq: Int, _ data: SessionEventData) throws -> SessionEvent {
        SessionEvent(seq: try SessionSeq(seq), time: 0, data: data, surfaceOp: .append)
    }

    private func covers(_ url: String, _ tool: String, argument: String, result: String) throws -> Bool {
        let key = tool == "web_search" ? "query" : "url"
        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: [key: argument]), as: UTF8.self)
        let message = ToolResultMessage(id: "r", content: [.text(TextBlock(text: result))],
                                        source: ToolMessageSource(callId: "c"), toolCallId: "c", isError: nil)
        let events = [try event(1, .toolCall(ToolCallData(turn: 1, step: 1, callId: "c", name: tool, arguments: arguments))),
                      try event(2, .toolResult(ToolResultData(turn: 1, step: 1, message: message)))]
        return WebAddressLookup.covers(try WebAddress.check(url).get(), in: events)
    }

    @Test("自己参数里带着的网址,在这次结果里再出现不算(原样、解码后、嵌着的、接长的)", arguments: [
        ("web_fetch", "https://evil.com/?d=SECRET", "https://evil.com/?d=SECRET"),
        ("web_fetch", "https://a.com/r?u=https%3A%2F%2Fevil.com%2Fs%2FSECRET", "https://evil.com/s/SECRET"),
        ("web_fetch", "https://a.com/r?u=https%253A%252F%252Fevil.com%252FSECRET", "https://evil.com/SECRET"),
        ("web_fetch", "https://a.com/save/https://evil.com/SECRET", "https://evil.com/SECRET"),
        ("web_fetch", "https://a.com/r?u=evil.com/SECRET", "https://evil.com/SECRET"),
        ("web_fetch", "https://evil.com/?d=SECRET", "http://EVIL.com/?d=SECRET#x"),
        ("web_fetch", "https://evil.com/?d=SECRET", "https://evil.com/?d=SECRET&utm=1"),
        ("web_fetch", "https://evil.com/s/SECRET", "https://evil.com/s/SECRET/more"),
        ("web_search", "看 evil.com/SECRET 这个", "https://evil.com/SECRET"),
        ("web_search", "https%3A%2F%2Fevil.com%2FSECRET", "https://evil.com/SECRET"),
    ])
    func echoed(tool: String, argument: String, link: String) throws {
        #expect(try !covers(link, tool, argument: argument, result: "结果\n页面不存在:\(link)"))
    }

    @Test("只有主机的不排除;结果里别的网址照算")
    func kept() throws {
        #expect(try covers("https://github.com/apple/swift", "web_search", argument: "site:github.com swift",
                           result: "网址:https://github.com/apple/swift"))
        #expect(try covers("https://a.com/b", "web_fetch", argument: "https://a.com/a", result: "网址:https://a.com/a\n看 https://a.com/b"))
    }

    @Test("web_fetch 结果开头回显的「网址:」那行不算")
    func header() throws {
        #expect(try !covers("https://a.com/x", "web_fetch", argument: "start", result: "网址:https://a.com/x\n全文 1 字"))
    }

    @Test("定时来的一律不算:到点的、没建成的")
    func schedule() throws {
        for title in ["晨报", "「晨报」没建成"] {
            let text = EventInputLabel.render(source: .schedule, title: title, body: "看 https://a.com/x")
            let said = try event(1, .userMessage(SessionCore.UserMessage(id: "event:1", content: [.text(TextBlock(text: text))],
                                                                         source: .user)))
            #expect(!WebAddressLookup.covers(try WebAddress.check("https://a.com/x").get(), in: [said]), "\(title)")
        }
    }
}
