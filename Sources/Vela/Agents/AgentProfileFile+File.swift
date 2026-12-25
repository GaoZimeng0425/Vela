import Foundation
import Session

extension AgentProfileFile {
    /// 写成 `~/.vela/agents/<id>.json` 的文本(设置页保存用,ADR-0038):字段与手写的写法同一套,读回来是同一份改动。
    /// 键按字母排;没写的字段不进文件
    static func fileData(_ draft: Draft) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(File(draft))
    }

    /// 一段 agent 配置文件文本的问题(读的那一套的话:字段写法、工具名的写法、说明的长短)
    static func problems(in data: Data) -> [String] {
        if case .failure(let errors) = parse(data) { return errors.problems }
        return []
    }
}

extension AgentProfileFile.Draft {
    /// 表单里的值落成文件里要写的(设置页保存用,ADR-0038):只留与 `base` 不同的字段。
    /// `base` 是内建的那一份;没有内建的(新 agent)是 nil,与默认值比。改了内建的哪一项,文件里就只有哪一项,
    /// 没改的沿用内建——内建以后更新了,没改的那些跟着变。文字留空的、工具选「沿用内建」的也不写。
    /// 主 Agent 一次只跑一轮:maxConcurrent 在它的文件里写了算错(ADR-0037),所以永远不写,不管表单里填的是什么
    init(summary: String, systemPrompt: String, tools: Tools?, skills: [String], mcp: [String], plugins: [String] = [],
         observesScreen: ScreenObservation, usesScreen: Bool, maxConcurrent: Int, base: AgentProfile?) {
        func written(_ text: String, against builtin: String?) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || text == builtin ? nil : text
        }
        self.summary = written(summary, against: base?.summary)
        self.systemPrompt = written(systemPrompt, against: base?.systemPrompt)
        self.tools = tools == base?.toolNames.map(Tools.only) ? nil : tools
        self.skills = skills == (base?.skillNames ?? []) ? nil : skills
        self.mcp = mcp == (base?.mcpServers ?? []) ? nil : mcp
        self.plugins = plugins == (base?.plugins ?? []) ? nil : plugins
        let isMain = base?.id == AgentProfile.mainID
        self.observesScreen = observesScreen != (base?.observesScreen ?? .everyStep) ? observesScreen : nil
        self.usesScreen = usesScreen != (base?.usesScreen ?? true) ? usesScreen : nil
        self.maxConcurrent = !isMain && maxConcurrent != (base?.maxConcurrent ?? 1) ? maxConcurrent : nil
    }
}

extension AgentProfileStore {
    /// 一份改动写成 `id` 这一种 agent 的配置文件有没有问题(设置页保存与表单里边填边查用,ADR-0038):空 = 能保存。
    /// 与加载时同一套检查——文件名的规矩、字段的写法、新 agent 要有的两项、主 Agent 用不上的字段;问题原文照那一套
    static func fileProblems(id: String, draft: AgentProfileFile.Draft,
                             builtins: [AgentProfile] = AgentProfile.builtinWorkers) -> [String] {
        guard let data = try? AgentProfileFile.fileData(draft) else { return ["配置写不成文件"] }
        return fileProblems(id: id, in: data, builtins: builtins)
    }

    /// 一段 agent 配置文件文本能不能当成 `id` 这一种 agent 采用(同上)
    static func fileProblems(id: String, in data: Data,
                             builtins: [AgentProfile] = AgentProfile.builtinWorkers) -> [String] {
        let draft: AgentProfileFile.Draft
        switch AgentProfileFile.parse(data) {
        case .failure(let errors): return errors.problems
        case .success(let parsed): draft = parsed
        }
        guard TriggerConfig.isValidName(id) else { return [badIDMessage] }
        guard !reservedIDs.contains(id) else { return [reservedMessage(id)] }
        let builtin = id == AgentProfile.mainID ? AgentProfile.main : builtins.first { $0.id == id }
        switch resolve(id: id, draft: draft, builtin: builtin) {
        case .failure(let errors): return errors.problems
        case .success: return []
        }
    }
}

/// 文件的形状:没写的字段是 nil,不进 JSON
private struct File: Encodable {
    let summary: String?
    let systemPrompt: String?
    let tools: FileTools?
    let skills: [String]?
    let mcp: [String]?
    let plugins: [String]?
    let observesScreen: FileObservation?
    let usesScreen: Bool?
    let maxConcurrent: Int?

    init(_ draft: AgentProfileFile.Draft) {
        summary = draft.summary
        systemPrompt = draft.systemPrompt
        tools = draft.tools.map { tools in
            switch tools {
            case .all: .all
            case .only(let names): .list(names.sorted())
            }
        }
        skills = draft.skills
        mcp = draft.mcp
        plugins = draft.plugins
        observesScreen = draft.observesScreen.map(FileObservation.init)
        usesScreen = draft.usesScreen
        maxConcurrent = draft.maxConcurrent
    }
}

/// `observesScreen` 在文件里的写法:true、false 或 "onDemand"
private struct FileObservation: Encodable {
    let value: ScreenObservation

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case .everyStep: try container.encode(true)
        case .never: try container.encode(false)
        case .onDemand: try container.encode(AgentProfileFile.onDemandValue)
        }
    }
}

/// `tools` 在文件里的两种写法:`"all"`,或工具名的数组
private enum FileTools: Encodable {
    case all
    case list([String])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .all: try container.encode("all")
        case .list(let names): try container.encode(names)
        }
    }
}
