import EventCore
import Foundation
import MCPServer
import Session
import TaskBoard

/// 一个 agent 配置文件里写了什么。没写的字段是 nil:覆盖内建的沿用内建的,新 agent 取默认
enum AgentProfileFile {
    struct Draft: Equatable {
        /// `tools` 写了什么:全部执行工具,或只留这几个(名字可带尾部的 `*`)
        enum Tools: Equatable { case all, only(Set<String>) }

        var summary: String?
        var systemPrompt: String?
        var tools: Tools?
        var skills: [String]?
        var mcp: [String]?
        var observesScreen: Bool?
        var usesScreen: Bool?
        var maxConcurrent: Int?

        /// 一个字段都没写
        var isBlank: Bool {
            summary == nil && systemPrompt == nil && tools == nil && skills == nil && mcp == nil
                && observesScreen == nil && usesScreen == nil && maxConcurrent == nil
        }
    }

    static let allowedKeys: Set<String> = [
        "summary", "systemPrompt", "tools", "skills", "mcp", "observesScreen", "usesScreen", "maxConcurrent",
    ]
    static let maxFileBytes = 256 * 1024
    static let maxSummaryLength = 200
    static let maxConcurrentRange = 1...8
    static let toolsMessage = "tools 要是工具名数组(如 [\"run_script\", \"mcp__github__*\"]),或写 \"all\" 表示全部执行工具"

    /// 解析一个文件;这一份里的错一次报全
    static func parse(_ data: Data) -> Result<Draft, AgentProfileFileErrors> {
        let root: JSON
        do {
            root = try JSONDecoder().decode(JSON.self, from: data)
        } catch {
            return .failure(AgentProfileFileErrors(["不是合法的 JSON"]))
        }
        guard case .object(let object) = root else { return .failure(AgentProfileFileErrors(["最外层要是一个对象 {…}"])) }
        var problems: [String] = []
        for key in object.keys.sorted() where !allowedKeys.contains(key) {
            problems.append("有认不得的字段「\(key)」(只认 \(allowedKeys.sorted().joined(separator: "、")))")
        }
        var draft = Draft()
        switch object["summary"] {
        case nil: break
        case .string(let text)? where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= maxSummaryLength:
            draft.summary = text
        default:
            problems.append("summary 要是非空字符串,不超过 \(maxSummaryLength) 字(一句话说明这种活管什么)")
        }
        switch object["systemPrompt"] {
        case nil: break
        case .string(let text)? where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            draft.systemPrompt = text
        default:
            problems.append("systemPrompt 要是非空字符串(整份系统提示词)")
        }
        switch object["tools"] {
        case nil: break
        case .string("all")?:
            draft.tools = .all
        case .array(let values)?:
            var names: Set<String> = []
            for value in values {
                guard case .string(let name) = value, isToolPattern(name) else {
                    problems.append(toolsMessage)
                    names = []
                    break
                }
                names.insert(name)
            }
            if !names.isEmpty || values.isEmpty { draft.tools = .only(names) }
        default:
            problems.append(toolsMessage)
        }
        draft.skills = nameList(object["skills"], key: "skills", valid: SkillLibrary.isValidName, rule: SkillLibrary.nameRule,
                                problems: &problems)
        draft.mcp = nameList(object["mcp"], key: "mcp", valid: MCPServerConfig.isValidName,
                             rule: "1–32 个小写字母、数字、- 或 _,以字母或数字开头,不含连续下划线", problems: &problems)
        for key in ["observesScreen", "usesScreen"] {
            switch object[key] {
            case nil: break
            case .bool(let flag)?: if key == "observesScreen" { draft.observesScreen = flag } else { draft.usesScreen = flag }
            default:
                problems.append("\(key) 要是 true 或 false")
            }
        }
        switch object["maxConcurrent"] {
        case nil: break
        case .number(let value)? where value == value.rounded() && maxConcurrentRange.contains(Int(value)):
            draft.maxConcurrent = Int(value)
        default:
            problems.append("maxConcurrent 要是 \(maxConcurrentRange.lowerBound)–\(maxConcurrentRange.upperBound) 之间的整数")
        }
        return problems.isEmpty ? .success(draft) : .failure(AgentProfileFileErrors(problems))
    }

    /// 一串名字:数组,每项是合乎写法的字符串
    private static func nameList(_ value: JSON?, key: String, valid: (String) -> Bool, rule: String,
                                 problems: inout [String]) -> [String]? {
        guard let value else { return nil }
        guard case .array(let values) = value else {
            problems.append("\(key) 要是名字的数组,每个是\(rule)")
            return nil
        }
        let names: [String] = values.compactMap { value -> String? in
            if case .string(let text) = value { return text }
            return nil
        }
        guard names.count == values.count, names.allSatisfy(valid) else {
            problems.append("\(key) 要是名字的数组,每个是\(rule)")
            return nil
        }
        // 重复的只留一个(同一个 skill 不拼两遍、同一台 server 不连两次)
        return names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    /// 工具名的写法:字母、数字、下划线、连字符,可在末尾带一个 `*`(按前缀对,给 MCP 的工具用)。
    /// 对的时候按原样对、区分大小写:内建工具都是小写,MCP 工具的名字由 server 定
    static func isToolPattern(_ name: String) -> Bool {
        let body = name.hasSuffix("*") ? String(name.dropLast()) : name
        return (1...128).contains(name.unicodeScalars.count) && !body.isEmpty && body.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }
}

/// 一个 agent 配置文件的全部问题
struct AgentProfileFileErrors: Error, Equatable {
    let problems: [String]

    init(_ problems: [String]) {
        self.problems = problems
    }
}

/// `~/.vela/agents/`:用户定义的干活 Agent(ADR-0016 第 1 条)。
///
/// 一个文件一种(`<id>.json`),文件名就是 id——任务类型、路由表里的节点 id。与内建的同名就覆盖它:写了的字段换掉,
/// 没写的沿用内建的。认不得的字段一律算错(同 triggers.json);一个文件里的错一次报全。
/// 坏的文件不采用(覆盖内建的那份坏了就用内建的),其余照用,问题逐个报出来。
///
/// ```jsonc
/// {
///   "summary": "管 Git 仓库:提交、开 PR、看 issue",   // 新 agent 必写:主 Agent 据此挑类型
///   "systemPrompt": "你是……",                       // 新 agent 必写:整份系统提示词
///   "tools": ["run_script", "mcp__github__*"],     // 可省 = 全部执行工具
///   "skills": ["commit-style"],                     // 可省:按名引用 ~/.vela/skills 里的 skill
///   "mcp": ["github"],                              // 可省:挂载 ~/.vela/mcp.json 里的 server
///   "observesScreen": false,                        // 可省,默认 true:每一步发请求前采不采屏幕观察
///   "usesScreen": false,                            // 可省,默认 true:会不会动键鼠、抢前台
///   "maxConcurrent": 2                              // 可省,默认 1
/// }
/// ```
///
/// 启动时读一次;运行中改了,用对话窗口的 /reload 重新读(ConfigReloader,ADR-0031),不用重启 app。
enum AgentProfileStore {
    struct Loaded: Equatable {
        /// 内建的加用户的,按 id 排
        var profiles: [AgentProfile]
        /// 问题(`文件名:原因`),按文件名排
        var problems: [String]
        /// 用户新定义的
        var added: [String]
        /// 覆盖了内建的
        var overridden: [String]
    }

    /// 不许拿来当 agent id 的名字:路由表里系统占用的节点 id,与任务事件的保留后缀
    static var reservedIDs: Set<String> {
        Set([TaskRouteRules.mainNodeID, TaskRouteRules.boardNodeID, BuiltinRoutes.appSource, BuiltinRoutes.voiceEntry,
             BuiltinRoutes.keyboardEntry, TriggerConfig.webhookEntry, TriggerConfig.scheduleEntry])
            .union(TaskEventType.reservedSuffixes)
    }

    static func load(from directory: URL, builtins: [AgentProfile] = AgentProfile.builtinWorkers,
                     reserved: Set<String> = AgentProfileStore.reservedIDs) -> Loaded {
        var profiles = Dictionary(uniqueKeysWithValues: builtins.map { ($0.id, $0) })
        var loaded = Loaded(profiles: [], problems: [], added: [], overridden: [])
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let fileName = file.lastPathComponent
            guard fileName.lowercased().hasSuffix(".json") else {
                loaded.problems.append("\(fileName):只认 .json 文件,一个文件一种 agent")
                continue
            }
            let id = (fileName as NSString).deletingPathExtension
            guard TriggerConfig.isValidName(id) else {
                loaded.problems.append("\(fileName):文件名就是 agent 的 id,要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头")
                continue
            }
            guard !reserved.contains(id) else {
                loaded.problems.append("\(fileName):「\(id)」是系统留着的名字,换一个")
                continue
            }
            // 先查大小再读(与 mcp.json、triggers.json 同一个口径),不放心的文件不整个读进内存
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
            guard let bytes = size?.intValue, bytes <= AgentProfileFile.maxFileBytes,
                  let data = try? Data(contentsOf: file) else {
                loaded.problems.append("\(fileName):读不出(或超过 \(AgentProfileFile.maxFileBytes / 1024) KiB)")
                continue
            }
            let builtin = builtins.first { $0.id == id }
            let prefix: (String) -> String = { "\(fileName):\($0)" }
            switch AgentProfileFile.parse(data).mapError { AgentProfileFileErrors($0.problems.map(prefix)) } {
            case .failure(let problems):
                loaded.problems += problems.problems
            case .success(let draft):
                switch resolve(id: id, draft: draft, builtin: builtin).mapError({ AgentProfileFileErrors($0.problems.map(prefix)) }) {
                case .failure(let problems):
                    loaded.problems += problems.problems
                case .success(let profile):
                    profiles[id] = profile
                    if builtin != nil { loaded.overridden.append(id) } else { loaded.added.append(id) }
                }
            }
        }
        loaded.profiles = profiles.values.sorted { $0.id < $1.id }
        return loaded
    }

    /// 一份草稿落到一种 agent 上:`id` 固定取文件名,其余字段写了的用写的、没写的沿用内建的(没有内建的取默认)
    static func resolve(id: String, draft: AgentProfileFile.Draft, builtin: AgentProfile?) -> Result<AgentProfile, AgentProfileFileErrors> {
        var problems: [String] = []
        let summary = draft.summary ?? builtin?.summary
        let systemPrompt = draft.systemPrompt ?? builtin?.systemPrompt
        if summary == nil { problems.append("新 agent 要有 summary(一句话说明这种活管什么,主 Agent 据此挑类型)") }
        if systemPrompt == nil { problems.append("新 agent 要有 systemPrompt(整份系统提示词)") }
        guard problems.isEmpty, let summary, let systemPrompt else { return .failure(AgentProfileFileErrors(problems)) }
        let toolNames: Set<String>? = switch draft.tools {
        case .all?: nil
        case .only(let names)?: names
        case nil: builtin?.toolNames
        }
        return .success(AgentProfile(
            id: id, summary: summary, systemPrompt: systemPrompt, toolNames: toolNames,
            observesScreen: draft.observesScreen ?? builtin?.observesScreen ?? true,
            usesScreen: draft.usesScreen ?? builtin?.usesScreen ?? true,
            maxConcurrent: draft.maxConcurrent ?? builtin?.maxConcurrent ?? 1,
            skillNames: draft.skills ?? builtin?.skillNames ?? [],
            mcpServers: draft.mcp ?? builtin?.mcpServers ?? []))
    }
}
