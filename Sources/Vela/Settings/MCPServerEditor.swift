import MCPServer
import SwiftUI

/// 添加或编辑 MCP server 的弹窗里的草稿:文字照填的留着,落成定义时才收拾(`server`)
struct MCPServerDraft: Equatable {
    enum Kind: String, CaseIterable {
        case local = "本地命令"
        case remote = "远程地址"
    }

    var name = ""
    var kind: Kind = .local
    var command = ""
    /// 一行一个
    var args = ""
    /// 一行一个,KEY=值
    var env = ""
    var url = ""
    /// 一行一个,名字: 值
    var headers = ""
    /// 秒;留空 = 默认
    var startup = ""

    init(existing: MCPServerConfig? = nil) {
        guard let existing else { return }
        name = existing.name
        startup = existing.startupSeconds == MCPServerConfig.defaultStartupSeconds ? "" : String(existing.startupSeconds)
        switch existing.transport {
        case .stdio(let command, let args, let env):
            kind = .local
            self.command = command
            self.args = args.joined(separator: "\n")
            self.env = Self.lines(env, separator: "=")
        case .http(let url, let headers):
            kind = .remote
            self.url = url.absoluteString
            self.headers = Self.lines(headers, separator: ": ")
        }
    }

    /// 落成 server 的定义。名字、命令、地址、参数两边的空白去掉;写不成结构的几处(环境变量没有 =、启动等待不是整数)
    /// 在这里放一个能过的值,由 `localProblems` 另报
    var server: MCPServerConfig {
        let transport: MCPServerConfig.Transport
        switch kind {
        case .local:
            transport = .stdio(command: command.trimmingCharacters(in: .whitespacesAndNewlines), args: SettingsText.names(args),
                               env: Self.pairs(env, separators: ["="]))
        case .remote:
            let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
            // 写不出地址时放一个一定不合格的,让读的那一套照原样报出来
            transport = .http(url: URL(string: address) ?? URL(string: "https://")!,
                              headers: Self.pairs(headers, separators: [":", "="]))
        }
        return MCPServerConfig(name: name.trimmingCharacters(in: .whitespacesAndNewlines), transport: transport,
                               startupSeconds: Int(startup.trimmingCharacters(in: .whitespaces)) ?? MCPServerConfig.defaultStartupSeconds)
    }

    /// 写不成结构的地方:读的那一套查不到(根本写不进文件),只能在这里查
    var localProblems: [String] {
        var problems: [String] = []
        switch kind {
        case .local:
            let bad = SettingsText.lines(env).filter { !$0.contains("=") }
            if !bad.isEmpty { problems.append("环境变量要写成 KEY=值,一行一个(没有 = 的:\(bad.joined(separator: "、")))") }
        case .remote:
            let bad = SettingsText.lines(headers).filter { !$0.contains(":") && !$0.contains("=") }
            if !bad.isEmpty { problems.append("请求头要写成 名字: 值,一行一个(没有冒号的:\(bad.joined(separator: "、")))") }
        }
        let seconds = startup.trimmingCharacters(in: .whitespaces)
        if !seconds.isEmpty, Int(seconds) == nil { problems.append("启动等待要是整数(秒)") }
        return problems
    }

    /// 写着记号、钥匙串里却没有这一格:新加的、改了名字的、地址换了主机的(令牌按主机存,不发给新主机)
    func markProblems(storedBefore: Set<ConfigSecrets.Slot>) -> [String] {
        let names = server.fields.filter { $0.value == ConfigSecrets.mark && !storedBefore.contains($0.slot) }.map(\.name).sorted()
        return names.isEmpty ? [] : ["\(names.joined(separator: "、")) 要直接填值:钥匙串里没有它的(地址换了主机也要重新填)"]
    }

    /// 一行一条,按先出现的那个分隔符切开;名字与值两边的空白去掉
    private static func pairs(_ text: String, separators: [String]) -> [String: String] {
        var pairs: [String: String] = [:]
        for line in SettingsText.lines(text) {
            let cuts = separators.compactMap { line.range(of: $0) }
            guard let cut = cuts.min(by: { $0.lowerBound < $1.lowerBound }) else { continue }
            let name = line[..<cut.lowerBound].trimmingCharacters(in: .whitespaces)
            let value = line[cut.upperBound...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { pairs[name] = value }
        }
        return pairs
    }

    private static func lines(_ map: [String: String], separator: String) -> String {
        map.keys.sorted().map { $0 + separator + (map[$0] ?? "") }.joined(separator: "\n")
    }
}

/// 添加或编辑一个 MCP server
struct MCPServerEditor: View {
    @ObservedObject var model: AgentConfigSettingsModel
    @State private var draft: MCPServerDraft
    /// 保存被拦下时的问题;格子一改就清掉
    @State private var failure: [String] = []
    @Environment(\.dismiss) private var dismiss
    /// 改已有的那一个时名字不能改
    private let isExisting: Bool
    /// 打开时就在钥匙串里的那几格
    private let storedBefore: Set<ConfigSecrets.Slot>

    init(model: AgentConfigSettingsModel, existing: MCPServerConfig?) {
        self.model = model
        _draft = State(initialValue: MCPServerDraft(existing: existing))
        isExisting = existing != nil
        storedBefore = existing?.storedSlots ?? []
    }

    /// 换上(或加上)这一个之后的整份定义:校验查的是整份。「添加」时顶掉了现有的一个不算数——那由 `newServerProblems` 另报
    private var candidate: MCPConfig {
        let server = draft.server
        var servers = model.mcp.config.servers
        servers.removeAll { $0.name == server.name }
        servers.append(server)
        return MCPConfig(servers: servers)
    }

    private var problems: [String] {
        draft.localProblems + draft.markProblems(storedBefore: storedBefore)
            + (isExisting ? [] : model.newServerProblems(name: draft.server.name))
            + MCPConfig.fileProblems(candidate)
            + failure
    }

    var body: some View {
        EditorFrame(title: isExisting ? "编辑 MCP server" : "添加 MCP server", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            Hinted(hint: "小写字母、数字、- 或 _,以字母或数字开头。添加后不能改:agent 的配置与钩子规则都按名字找它。") {
                TextField("名字", text: $draft.name)
                    .disabled(isExisting)
            }
            Picker("连法", selection: $draft.kind) {
                ForEach(MCPServerDraft.Kind.allCases, id: \.self) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            if draft.kind == .local {
                Hinted(hint: "Vela 负责拉起这个进程、接管道。写命令的名字(npx、uvx)或程序的完整路径。") {
                    TextField("命令", text: $draft.command)
                }
                LongField(name: "参数", text: $draft.args, lines: 1...6, monospaced: true, hint: "一行一个,两边的空白去掉。")
                LongField(name: "环境变量", text: $draft.env, lines: 1...6, monospaced: true,
                          hint: "一行一个,KEY=值,两边的空白去掉。值里可以写 ${变量名},取 Vela 进程的环境变量。认得出是密钥的,保存时存进钥匙串,之后只显示记号 ${keychain}。")
            } else {
                Hinted(hint: "http(s) 地址。只有本机地址允许 http,别的要求 https。") {
                    TextField("https://example.com/mcp", text: $draft.url)
                }
                LongField(name: "请求头", text: $draft.headers, lines: 1...6, monospaced: true,
                          hint: "一行一个,名字: 值。token 写在这里,如 Authorization: Bearer …,保存时存进钥匙串,之后只显示记号 ${keychain};记号代表整个值,要换就连 Bearer 一起重填。")
            }
            Hinted(hint: "拉起或连上、到工具清单到手最多等几秒,5–300。第一次用 npx 拉 server 要现下载,给得宽些。") {
                ShortField(name: "启动等待(秒,留空是 \(MCPServerConfig.defaultStartupSeconds))", text: $draft.startup)
            }
        }
        .onChange(of: draft) { _, _ in failure = [] }
    }

    private func save() async {
        switch await model.save(mcp: candidate, storing: [draft.server.name]) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}
