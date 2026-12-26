import Foundation
import Testing
@testable import Plugins

/// 嵌套太深的清单与 state.json:后面处理它们的代码都是递归的,几百层就让整个应用崩掉,每次启动都崩
struct PluginDepthTests {
    private func nested(_ depth: Int) -> String {
        String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth)
    }

    @Test func deepManifest() {
        let schema = #"{"type":"object","properties":{"x":"# + nested(200) + "}}"
        let action = #"{"name":"go","description":"d","inputSchema":"# + schema + "}"
        let result = manifest(#"{"name":"demo","services":{"s":{"command":"x","actions":["# + action + "]}}}")
        #expect(message(result)?.contains("嵌套超过") == true)
    }

    @Test func deepRecord() {
        let record = #"{"version":1,"enabled":true,"values":"# + nested(200) + "}"
        #expect(throws: PluginRecordError.self) { try PluginRecord.decode(Data(record.utf8)) }
        do { _ = try PluginRecord.decode(Data(record.utf8)) } catch {
            #expect((error as? PluginRecordError)?.reason.contains("嵌套超过") == true)
        }
    }

    @Test func bracketsInsideStringsDoNotCount() throws {
        let text = String(repeating: "[{", count: 200)
        _ = try parsed(manifest(#"{"name":"demo","description":"\#(text)","services":{"s":{"command":"x"}}}"#))
    }
}
