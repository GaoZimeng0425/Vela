import AgentCore
import EventCore
import Foundation
import MCPServer
import Plugins

/// 一个开着的插件里的一个动作
struct PluginActionEntry: Sendable, Equatable {
    let process: PluginProcessID
    let action: PluginAction
    /// 清单里给模型看的字(动作说明与参数结构里的键、值),清洗过的
    let summary: String
    let inputSchema: Data

    init(process: PluginProcessID, action: PluginAction) {
        self.process = process
        self.action = action
        summary = Self.shown(action.summary)
        let schema = try? JSONDecoder().decode(JSON.self, from: action.inputSchema)
        inputSchema = schema.flatMap { try? JSONEncoder().encode($0.mappingStrings(keys: true, Self.shown)) } ?? Data("{}".utf8)
    }

    /// 清单也是外来文字,另外去掉看不见的字
    private static func shown(_ text: String) -> String {
        let visible = text.unicodeScalars.filter {
            $0.properties.generalCategory != .format && !$0.properties.isDefaultIgnorableCodePoint
        }
        return EntryEventText.foreign(String(String.UnicodeScalarView(visible)))
    }

    /// send_event 的 `event` 写法
    var event: String { "\(process.plugin).\(action.name)" }

    var schema: ActionSchema {
        ActionSchema(name: event, description: summary, schema: inputSchema)
    }

    /// 说明与参数,超长的参数说明截掉
    var spec: ToolSpec {
        let base = schema.spec
        let parameters = base.parameters.map { parameter in
            let text = parameter.description
            let limit = PluginActionCatalog.parameterLimit
            let kept = text.utf8.count > limit ? ByteLimit.prefix(text, bytes: limit) + "…" : text
            return ToolParam(type: parameter.type, name: parameter.name, description: kept, required: parameter.required)
        }
        return ToolSpec(name: base.name, description: base.description, parameters: parameters)
    }
}

/// 一批动作的上限与写给模型看的样子
enum PluginActionCatalog {
    /// 一个参数的说明、一个插件的全部说明加起来的上限,按 UTF-8 字节(约 500、48000 个汉字)
    static let parameterLimit = 1_500
    static let catalogLimit = 144_000
    /// 不点名哪个插件时一次最多列这么多字节,再长只列名字与说明
    static let listLimit = 16_000

    static func size(_ entry: PluginActionEntry) -> Int {
        let spec = entry.spec
        return spec.parameters.reduce(spec.description.utf8.count) { $0 + $1.name.utf8.count + $1.description.utf8.count }
    }

    /// 每个插件各算各的额度,按清单里的先后装,装不下的不给 agent。返回留下的与每个插件没给的动作名
    static func fit(_ actions: [String: [PluginActionEntry]])
        -> (kept: [String: [PluginActionEntry]], omitted: [String: [String]]) {
        var kept: [String: [PluginActionEntry]] = [:]
        var omitted: [String: [String]] = [:]
        for (plugin, entries) in actions {
            var used = 0
            kept[plugin] = entries.filter { entry in
                let size = size(entry)
                guard used + size <= catalogLimit else {
                    omitted[plugin, default: []].append(entry.action.name)
                    return false
                }
                used += size
                return true
            }
        }
        return (kept, omitted)
    }

    /// 参数写法:一行一个。参数名与说明是作者写的,各自压成一行,伪造不出别的条目
    static func parameters(_ entry: PluginActionEntry) -> String {
        let lines = entry.spec.parameters.map { parameter in
            let text = AuthoredText.inline(parameter.description)
            let note = text.isEmpty ? "" : ":\(text)"
            return "  - \(AuthoredText.inline(parameter.name))(\(parameter.type),\(parameter.required ? "必填" : "可不给"))\(note)"
        }
        return lines.isEmpty ? "  参数:没有,arguments 给 {}" : (["  参数:"] + lines).joined(separator: "\n")
    }

    /// list_events 的正文。`named`:点了名的插件不缩;`asks`:这一档下发它会怎样
    static func listing(_ entries: [PluginActionEntry], named: Bool, asks: (PluginActionEntry) -> String) -> String {
        let full: String = entries.map { entry -> String in
            let waits = entry.action.answers ? "要等回话" : "不回话"
            return "- \(entry.event):\(AuthoredText.inline(entry.summary))\n  \(waits);\(asks(entry))\n\(parameters(entry))"
        }.joined(separator: "\n")
        if named || full.utf8.count <= listLimit { return full }
        let brief: [String] = entries.map { "- \($0.event):\(ByteLimit.prefix(AuthoredText.inline($0.summary), bytes: 200))" }
        return (["太长,只列名字与说明;带上 plugin 再查,看参数。"] + brief).joined(separator: "\n")
    }
}
