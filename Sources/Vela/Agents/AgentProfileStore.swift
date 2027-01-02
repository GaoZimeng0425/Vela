import EventCore
import Foundation
import MCPServer
import Plugins
import Session
import TaskBoard

/// 一个 agent 配置文件里写了什么。没写的字段是 nil:覆盖代码里那份的(主 Agent、外部 agent)沿用它的,别的取默认
enum AgentProfileFile {
    struct Draft: Equatable {
        /// `tools` 写了什么:全部执行工具,或只留这几个(名字可带尾部的 `*`)
        enum Tools: Equatable { case all, only(Set<String>) }

        var summary: String?
        var systemPrompt: String?
        var tools: Tools?
        var skills: [String]?
        var mcp: [String]?
        var plugins: [String]?
        var observesScreen: ScreenObservation?
        var usesScreen: Bool?
        var maxConcurrent: Int?
        var model: String?
        var effort: String?

        /// 一个字段都没写
        var isBlank: Bool {
            summary == nil && systemPrompt == nil && tools == nil && skills == nil && mcp == nil
                && plugins == nil && observesScreen == nil && usesScreen == nil && maxConcurrent == nil
                && model == nil && effort == nil
        }
    }

    static let allowedKeys: Set<String> = [
        "summary", "systemPrompt", "tools", "skills", "mcp", "plugins", "observesScreen", "usesScreen", "maxConcurrent",
        "model", "effort",
    ]
    static let maxFileBytes = 256 * 1024
    /// `observesScreen` 的第三种写法:第一次用到屏幕之后才看
    static let onDemandValue = "onDemand"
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
        draft.plugins = nameList(object["plugins"], key: "plugins", valid: PluginName.isValid,
                                 rule: "1–32 个小写字母、数字或 -", problems: &problems)
        switch object["observesScreen"] {
        case nil: break
        case .bool(let flag)?: draft.observesScreen = flag ? .everyStep : .never
        case .string(Self.onDemandValue)?: draft.observesScreen = .onDemand
        default:
            problems.append("observesScreen 要是 true、false 或 \"\(Self.onDemandValue)\"")
        }
        switch object["usesScreen"] {
        case nil: break
        case .bool(let flag)?: draft.usesScreen = flag
        default:
            problems.append("usesScreen 要是 true 或 false")
        }
        switch object["maxConcurrent"] {
        case nil: break
        case .number(let value)? where value == value.rounded() && maxConcurrentRange.contains(Int(value)):
            draft.maxConcurrent = Int(value)
        default:
            problems.append("maxConcurrent 要是 \(maxConcurrentRange.lowerBound)–\(maxConcurrentRange.upperBound) 之间的整数")
        }
        switch object["model"] {
        case nil: break
        case .string(let text)? where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            draft.model = text
        default:
            problems.append("model 要是非空字符串(供应商名/模型名,或唯一的模型名)")
        }
        switch object["effort"] {
        case nil: break
        case .string(let text)? where ModelPreferences.effortLevels.contains(text):
            draft.effort = text
        default:
            problems.append("effort 要是 \(ModelPreferences.effortLevels.joined(separator: "、")) 之一")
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

/// `~/.vela/agents/`:用户定义的干活 Agent(ADR-0016 第 1 条),以及主 Agent 的配置(ADR-0037)。
///
/// 一个文件一种(`<id>.json`),文件名就是 id——任务类型、路由表里的节点 id。每份是完整定义(ADR-0064),
/// 只有主 Agent 与外部 agent 例外:它们留在代码里,文件里写了的字段换掉。认不得的字段一律算错(同 triggers.json);
/// 一个文件里的错一次报全。坏的文件不采用(主 Agent 与外部 agent 的坏了就用代码里的),其余照用,问题逐个报出来。
///
/// ```jsonc
/// {
///   "summary": "管 Git 仓库:提交、开 PR、看 issue",   // 新 agent 必写:主 Agent 据此挑类型
///   "systemPrompt": "你是……",                       // 新 agent 必写:整份系统提示词
///   "tools": ["run_script", "mcp__github__*"],     // 可省 = 全部执行工具
///   "skills": ["commit-style"],                     // 可省:按名引用 ~/.vela/skills 里的 skill
///   "mcp": ["github"],                              // 可省:挂载 ~/.vela/mcp.json 里的 server
///   "observesScreen": "onDemand",                   // 可省,默认 true:每一步发请求前采屏幕观察;false 不采;
///                                                   //   "onDemand" = 这次运行第一次用到屏幕之后才采
///   "usesScreen": false,                            // 可省,默认 true:开工就占住屏幕;false = 第一次动屏幕时才占
///   "maxConcurrent": 2,                             // 可省,默认 1
///   "model": "智谱/glm-5.3",                         // 可省:这个 agent 用的模型,默认全局决策模型(ADR-0047)
///   "effort": "max"                                 // 可省:思考强度,默认全局那一项
/// }
/// ```
///
/// `main.json` 是主 Agent 的配置:同一个格式,覆盖代码里的主 Agent。它默认不整篇引用 skill、不挂 MCP server,
/// 只写 `{"mcp": ["pulse"]}` 就能给它挂上(调用要放行);它按需看屏幕、第一次动屏幕时才占
/// (`observesScreen` 默认 "onDemand"、`usesScreen` 默认 false);它一次只跑一轮,所以 `maxConcurrent` 在这个文件里写了算错。
///
/// 启动时读一次;运行中改了自动重新加载(`ConfigReloader.startWatching`,也可以打 /reload),不用重启 app。
enum AgentProfileStore {
    struct Loaded: Equatable {
        /// 外部 agent 加用户目录里的干活 Agent,按 id 排序(主 Agent 不在其中,在 `main`)
        var profiles: [AgentProfile]
        /// 主 Agent 的配置:内建的那份,或 `main.json` 覆盖后的
        var main: AgentProfile = .main
        /// 问题(`文件名:原因`),按文件名排
        var problems: [String]
        /// 用户目录里定义的
        var added: [String]
    }

    /// 不许拿来当干活 Agent id 的名字:路由表里系统占用的节点 id,与任务事件的保留后缀。
    /// 主 Agent 的 id(`main`)不在这里:它固定是主 Agent 自己那份配置的名字
    static var reservedIDs: Set<String> {
        Set([TaskRouteRules.boardNodeID, BuiltinRoutes.appSource, BuiltinRoutes.voiceEntry,
             BuiltinRoutes.keyboardEntry, TriggerConfig.webhookEntry, TriggerConfig.scheduleEntry,
             PluginRoutes.nodeID, DreamNode.nodeID])
            .union(TaskEventType.reservedSuffixes)
    }

    /// 文件名不像 agent 的 id 时的说明(加载与设置页保存共用,ADR-0038)
    static let badIDMessage = "文件名就是 agent 的 id,要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头"

    /// 文件名是系统留着的名字时的说明(同上)
    static func reservedMessage(_ id: String) -> String { "「\(id)」是系统留着的名字,换一个" }

    static func load(from directory: URL, reserved: Set<String> = AgentProfileStore.reservedIDs) -> Loaded {
        let external = AgentProfile.externalWorkers
        var profiles = Dictionary(uniqueKeysWithValues: external.map { ($0.id, $0) })
        var loaded = Loaded(profiles: [], problems: [], added: [])
        var files: [URL] = []
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles])
        } catch CocoaError.fileReadNoSuchFile {
            // 目录还没有:一个身份也没定义
        } catch {
            loaded.problems.append("agents 目录列不出:\(error.localizedDescription)")
        }
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let fileName = file.lastPathComponent
            guard fileName.lowercased().hasSuffix(".json") else {
                loaded.problems.append("\(fileName):只认 .json 文件,一个文件一种 agent")
                continue
            }
            let id = (fileName as NSString).deletingPathExtension
            guard TriggerConfig.isValidName(id) else {
                loaded.problems.append("\(fileName):\(badIDMessage)")
                continue
            }
            guard !reserved.contains(id) else {
                loaded.problems.append("\(fileName):\(reservedMessage(id))")
                continue
            }
            // 与 mcp.json、triggers.json 同一个读法:先查大小再读;不是普通文件的不读(管道会一直等,把启动卡住)
            guard case .success(let data)? = RegularFile.read(file, maxBytes: AgentProfileFile.maxFileBytes) else {
                loaded.problems.append("\(fileName):读不出(或超过 \(AgentProfileFile.maxFileBytes / 1024) KiB)")
                continue
            }
            if id == AgentProfile.mainID {
                loadMain(data, fileName: fileName, into: &loaded)
                continue
            }
            let base = external.first { $0.id == id }
            let prefix: (String) -> String = { "\(fileName):\($0)" }
            switch AgentProfileFile.parse(data).mapError { AgentProfileFileErrors($0.problems.map(prefix)) } {
            case .failure(let problems):
                loaded.problems += problems.problems
            case .success(let draft):
                switch resolve(id: id, draft: draft, base: base).mapError({ AgentProfileFileErrors($0.problems.map(prefix)) }) {
                case .failure(let problems):
                    loaded.problems += problems.problems
                case .success(let profile):
                    profiles[id] = profile
                    if base == nil { loaded.added.append(id) }
                }
            }
        }
        loaded.profiles = profiles.values.sorted { $0.id < $1.id }
        return loaded
    }

    /// 主 Agent 用不上的字段:在 `main.json` 里写了算错(查在 `resolve` 里,加载与设置页保存共用)
    static let mainUnusedFields = ["maxConcurrent"]

    /// 读 `main.json`(ADR-0037):与干活 Agent 同一个格式、同一条落地的路,底子是代码里的主 Agent。
    /// 它一次只跑一轮,`maxConcurrent` 写了整个文件不采用——不静默忽略
    private static func loadMain(_ data: Data, fileName: String, into loaded: inout Loaded) {
        let prefix: (String) -> String = { "\(fileName):\($0)" }
        let prefixed: (AgentProfileFileErrors) -> AgentProfileFileErrors = { AgentProfileFileErrors($0.problems.map(prefix)) }
        let draft: AgentProfileFile.Draft
        switch AgentProfileFile.parse(data).mapError(prefixed) {
        case .failure(let failure): loaded.problems += failure.problems; return
        case .success(let parsed): draft = parsed
        }
        switch resolve(id: AgentProfile.mainID, draft: draft, base: .main).mapError(prefixed) {
        case .failure(let failure): loaded.problems += failure.problems
        case .success(let profile): loaded.main = profile
        }
    }

    /// 一份草稿落到一种 agent 上:`id` 固定取文件名,其余字段写了的用写的。`base` 只有主 Agent 与外部 agent 有
    /// (代码里那份,没写的沿用它);别的身份没写的取默认
    static func resolve(id: String, draft: AgentProfileFile.Draft, base: AgentProfile?) -> Result<AgentProfile, AgentProfileFileErrors> {
        var problems: [String] = []
        if id == AgentProfile.mainID {
            if draft.maxConcurrent != nil {
                problems.append("主 Agent 一次只跑一轮,\(mainUnusedFields.joined(separator: "、")) 用不上,写了不采用")
            }
        }
        if base?.external != nil,
           draft.systemPrompt != nil || draft.tools != nil || draft.skills != nil || draft.mcp != nil || draft.plugins != nil
           || draft.observesScreen != nil || draft.usesScreen != nil || draft.model != nil || draft.effort != nil {
            problems.append("\(id) 用它自己的模型、工具与设置,这里只能写 summary 与 maxConcurrent")
        }
        let summary = draft.summary ?? base?.summary
        let systemPrompt = draft.systemPrompt ?? base?.systemPrompt
        if summary == nil { problems.append("新 agent 要有 summary(一句话说明这种活管什么,主 Agent 据此挑类型)") }
        if systemPrompt == nil { problems.append("新 agent 要有 systemPrompt(整份系统提示词)") }
        guard problems.isEmpty, let summary, let systemPrompt else { return .failure(AgentProfileFileErrors(problems)) }
        let toolNames: Set<String>? = switch draft.tools {
        case .all?: nil
        case .only(let names)?: names
        case nil: base?.toolNames
        }
        return .success(AgentProfile(
            id: id, summary: summary, systemPrompt: systemPrompt, toolNames: toolNames,
            observesScreen: draft.observesScreen ?? base?.observesScreen ?? true,
            usesScreen: draft.usesScreen ?? base?.usesScreen ?? true,
            maxConcurrent: draft.maxConcurrent ?? base?.maxConcurrent ?? 1,
            skillNames: draft.skills ?? base?.skillNames ?? [],
            mcpServers: draft.mcp ?? base?.mcpServers ?? [],
            plugins: draft.plugins ?? base?.plugins ?? [], external: base?.external,
            model: draft.model ?? base?.model, effort: draft.effort ?? base?.effort))
    }
}
