import Foundation
import Testing
@testable import AgentCore

/// JSONValue:工具参数的无损载体(替代旧 [String: String] + 手拼 JSON)。
@Suite("JSONValue", .timeLimit(.minutes(1)))
struct JSONValueTests {
    @Test("解析:对象/数组/数字/布尔/null 全类型保真")
    func parseAllKinds() throws {
        let value = try #require(JSONValue.parse(#"{"s":"你好","n":12.5,"i":100,"b":true,"z":null,"a":[1,"x"]}"#))
        #expect(value["s"] == .string("你好"))
        #expect(value["n"] == .number(12.5))
        #expect(value["i"] == .number(100))
        #expect(value["b"] == .bool(true))
        #expect(value["z"] == .null)
        #expect(value["a"] == .array([.number(1), .string("x")]))
    }

    @Test("非法 JSON → nil")
    func parseInvalid() {
        #expect(JSONValue.parse("{oops") == nil)
        #expect(JSONValue.parse("") == nil)
    }

    @Test("编码:引号/换行/反斜杠正确转义,往返无损(旧 encodeArgs 的 bug 回归)")
    func roundTripEscaping() throws {
        let tricky = JSONValue.object([
            "text": .string("他说\"你好\"\n第二行 \\ 结尾"),
            "x": .number(100),
        ])
        let encoded = tricky.encoded()
        #expect(JSONValue.parse(encoded) == tricky)
    }

    @Test("编码:键序稳定(字典序),整数不带小数点")
    func stableEncoding() {
        let value = JSONValue.object(["b": .number(2), "a": .string("1")])
        #expect(value.encoded() == #"{"a":"1","b":2}"#)
        #expect(JSONValue.object([:]).encoded() == "{}")
    }

    @Test("取值:字符串/数字互通(模型常把数字写成字符串)")
    func accessors() {
        #expect(JSONValue.number(100).stringValue == "100")
        #expect(JSONValue.number(1.5).stringValue == "1.5")
        #expect(JSONValue.string(" 42 ").doubleValue == 42)
        #expect(JSONValue.bool(true).stringValue == "true")
        #expect(JSONValue.string("abc").doubleValue == nil)
        #expect(JSONValue.null.stringValue == nil)
        #expect(JSONValue.string("x")["k"] == nil)  // 非对象下标 → nil
    }

    @Test("ToolCall 便捷取参:string/number,缺参 nil")
    func toolCallAccessors() {
        let call = ToolCall(id: "c1", name: "click", arguments: .object(["x": .number(10), "y": .string("20")]))
        #expect(call.number("x") == 10)
        #expect(call.number("y") == 20)
        #expect(call.string("x") == "10")
        #expect(call.string("missing") == nil)

        let legacy = ToolCall(name: "open_app", args: ["name": "微信"])
        #expect(legacy.string("name") == "微信")
        #expect(legacy.argumentSummary == "微信")
    }
}
