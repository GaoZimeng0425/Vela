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
    /// 一种 agent 的完整定义:每个字段都写(初始化、迁移与插件指派用)
    init(complete profile: AgentProfile) {
        self.init(
            summary: profile.summary, systemPrompt: profile.systemPrompt,
            tools: profile.toolNames.map(Tools.only) ?? .all, skills: profile.skillNames, mcp: profile.mcpServers,
            plugins: profile.plugins, observesScreen: profile.observesScreen, usesScreen: profile.usesScreen,
            maxConcurrent: profile.maxConcurrent, model: profile.model, effort: profile.effort)
    }

    /// 没写的字段从 `full` 补上,写过的原样
    func filling(from full: Self) -> Self {
        Self(summary: summary ?? full.summary, systemPrompt: systemPrompt ?? full.systemPrompt, tools: tools ?? full.tools,
             skills: skills ?? full.skills, mcp: mcp ?? full.mcp, plugins: plugins ?? full.plugins,
             observesScreen: observesScreen ?? full.observesScreen, usesScreen: usesScreen ?? full.usesScreen,
             maxConcurrent: maxConcurrent ?? full.maxConcurrent, model: model ?? full.model, effort: effort ?? full.effort)
    }

    /// 表单里的值落成文件里要写的(设置页保存用,ADR-0038)。`base` 是代码里那一份,只有主 Agent 与外部 agent 有:
    /// 只留与它不同的字段。别的身份(nil)写完整定义(ADR-0064);文字留空的不写,由检查报缺。
    /// 主 Agent 一次只跑一轮:maxConcurrent 在它的文件里写了算错(ADR-0037),所以永远不写,不管表单里填的是什么
    init(form summary: String, systemPrompt: String, tools: Tools?, skills: [String], mcp: [String], plugins: [String] = [],
         observesScreen: ScreenObservation, usesScreen: Bool, maxConcurrent: Int, model: String? = nil, effort: String? = nil,
         base: AgentProfile?) {
        func written(_ text: String, against known: String?) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || text == known ? nil : text
        }
        func changed<Value: Equatable>(_ value: Value, _ known: Value?) -> Value? { value == known ? nil : value }
        let isMain = base?.id == AgentProfile.mainID
        self.init(
            summary: written(summary, against: base?.summary), systemPrompt: written(systemPrompt, against: base?.systemPrompt),
            tools: base == nil ? tools ?? .all : tools == base?.toolNames.map(Tools.only) ? nil : tools,
            skills: changed(skills, base?.skillNames), mcp: changed(mcp, base?.mcpServers),
            plugins: changed(plugins, base?.plugins), observesScreen: changed(observesScreen, base?.observesScreen),
            usesScreen: changed(usesScreen, base?.usesScreen),
            maxConcurrent: isMain ? nil : changed(maxConcurrent, base?.maxConcurrent),
            model: model == base?.model ? nil : model, effort: effort == base?.effort ? nil : effort)
    }
}

extension AgentProfileStore {
    /// 一份改动写成 `id` 这一种 agent 的配置文件有没有问题(设置页保存与表单里边填边查用,ADR-0038):空 = 能保存。
    /// 与加载时同一套检查——文件名的规矩、字段的写法、要有的两项、主 Agent 用不上的字段;问题原文照那一套
    static func fileProblems(id: String, draft: AgentProfileFile.Draft) -> [String] {
        guard let data = try? AgentProfileFile.fileData(draft) else { return ["配置写不成文件"] }
        return fileProblems(id: id, in: data)
    }

    /// 一段 agent 配置文件文本能不能当成 `id` 这一种 agent 采用(同上)
    static func fileProblems(id: String, in data: Data) -> [String] {
        let draft: AgentProfileFile.Draft
        switch AgentProfileFile.parse(data) {
        case .failure(let errors): return errors.problems
        case .success(let parsed): draft = parsed
        }
        guard TriggerConfig.isValidName(id) else { return [badIDMessage] }
        guard !reservedIDs.contains(id) else { return [reservedMessage(id)] }
        let base = id == AgentProfile.mainID ? AgentProfile.main : AgentProfile.externalWorkers.first { $0.id == id }
        switch resolve(id: id, draft: draft, base: base) {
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
    let model: String?
    let effort: String?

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
        model = draft.model
        effort = draft.effort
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
