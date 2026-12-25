import Foundation
import Plugins
import Testing
@testable import Vela

/// 工具目录的上限按 UTF-8 字节算:组合符叠多少都只是一个「字」
@Suite("插件工具目录的字节上限")
struct PluginActionLimitTests {
    private static let stacked = "a" + String(repeating: "\u{301}", count: 400_000)

    private func entries(_ actions: [[String: Any]]) throws -> [PluginActionEntry] {
        let manifest: [String: Any] = ["name": "p", "services": ["s": ["command": "x", "actions": actions]]]
        let data = try JSONSerialization.data(withJSONObject: manifest)
        let parsed = PluginManifest.parse(folderName: "p",
                                          read: { $0 == ".claude-plugin/plugin.json" ? data : nil },
                                          list: { $0.isEmpty ? [".claude-plugin"] : nil })
        let process = PluginProcessID(plugin: "p", service: "s")
        return try parsed.get().services.flatMap(\.actions).map { PluginActionEntry(process: process, action: $0) }
    }

    private func action(_ name: String, _ description: String, parameter: String? = nil) -> [String: Any] {
        var properties: [String: Any] = [:]
        if let parameter { properties["x"] = ["type": "string", "description": parameter] }
        return ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties]]
    }

    private func bytes(_ entries: [PluginActionEntry]) -> [Int] {
        let ledger = PluginActionLedger(.init(availability: { _ in .ready }))
        let tools = PluginActionTools(caller: .main, actions: { entries }, ledger: ledger, handle: { nil })
        return tools.specs.map { spec in
            spec.parameters.reduce(spec.description.utf8.count) { $0 + $1.name.utf8.count + $1.description.utf8.count }
        }
    }

    @Test("叠满组合符的动作说明与参数说明:超限的整个丢掉,进不了目录")
    func combiningMarks() throws {
        let entry = try entries([action("go", Self.stacked, parameter: Self.stacked)])
        #expect(try #require(bytes(entry).first) < 4_000)
    }

    @Test("整份目录按字节算,装不下的写进没给的名单")
    func catalog() throws {
        let marks = "a" + String(repeating: "\u{301}", count: 1_000)
        let many = try entries((0..<200).map { action("f\($0)", marks) })
        let fitted = PluginActionTools.fit(["p": many])
        let kept = fitted.kept["p"] ?? []
        #expect(!kept.isEmpty && kept.count < 200 && fitted.omitted["p"]?.count == 200 - kept.count)
        #expect(bytes(kept).reduce(0, +) <= 144_000)
    }

    @Test("正常的中文说明不变短:参数 500 字、动作 1024 字原样带上")
    func chineseKept() throws {
        let entry = try entries([action("go", String(repeating: "字", count: 1_024),
                                        parameter: String(repeating: "参", count: 500))])
        let ledger = PluginActionLedger(.init(availability: { _ in .ready }))
        let spec = try #require(PluginActionTools(caller: .main, actions: { entry }, ledger: ledger, handle: { nil }).specs.first)
        #expect(spec.description.hasPrefix(String(repeating: "字", count: 1_024) + "\n"))
        #expect(spec.parameters.map(\.description) == [String(repeating: "参", count: 500)])
    }
}
