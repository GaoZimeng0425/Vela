import AgentCore
import CommonTools
import Darwin
import Foundation
import MCPServer
import Session

/// 钩子往循环的事件实例上挂(ADR-0028 第 12、15 节):读 hooks.json、逐条按事件名挂上——MCP 的规则先连规则涉及的 server,
/// 跑命令的规则不用连,直接挂。两个运行器都在内建挂钩注册完之后才调 `mount`,所以它排在后面:给结论的点上内建已经给了定论的它不再问,
/// 改写类的点上它看到的是内建改过的。主 Agent 的事件实例长住,每轮开头调一次;干活 Agent 每件任务新建实例,
/// 开工时调一次,之后随实例销毁。钩子调用不过门控:规则是用户自己写在配置里的,钩子做不了动作,只能给结论、改写、加话
final class HookMounting: @unchecked Sendable {
    /// /reload 的摘要用
    struct Report: Sendable, Equatable {
        /// 现在生效的规则数
        let rules: Int
        /// hooks.json 没采用时的问题(沿用上一份有效的规则)
        let problems: [String]
    }

    private let loader: HookConfigLoader
    private let client: MCPClient
    private let mcpConfig: @Sendable () -> MCPConfig
    /// 出事时报到这里(状态浮窗;同类 30 秒内一条由它做)
    private let announce: @Sendable (String) -> Void
    /// 跑命令那种规则的命令执行器(ADR-0028 第 15 节):真实现是用户的登录 shell,测试注入假的
    private let runner: any ScriptRunning
    private let mounts = MountTable()
    private let lock = NSLock()
    /// 上次报过的 hooks.json 问题(同一批不重复报)
    private var reportedConfigProblems: [String] = []
    /// 报过「没挂上」的规则:没连上时每轮开头都会再试,同一条只报一次
    private var reportedUnmounted = Set<String>()
    /// hooks.json 的监视(自动重读);没开就是 nil
    private var watcher: ConfigFileWatcher?

    /// userID:hooks.json 的属主必须是它(测试可注入别的 uid 模拟「不是自己的文件」)
    init(configURL: URL, client: MCPClient, mcpConfig: @escaping @Sendable () -> MCPConfig,
         announce: @escaping @Sendable (String) -> Void, runner: any ScriptRunning = ShellScriptRunner(policy: .userCommands),
         userID: uid_t = getuid()) {
        loader = HookConfigLoader(url: configURL, userID: userID)
        self.client = client
        self.mcpConfig = mcpConfig
        self.announce = announce
        self.runner = runner
        // 设置页写到一半被杀留下的临时文件,启动时清掉(同入口配置的做法)
        RegularFile.removeLeftovers(of: configURL)
        // 启动时读一次:配置文件的错不等第一次运行就报出来
        reportConfigProblems(loader.reload())
    }

    /// 挂到一个事件实例上。规则表没换版、上次也都挂上了:只把 server 再连一遍;
    /// 换了版(改过 hooks.json)或上次有规则没挂上:摘掉重挂。没有规则:把以前挂的摘掉
    func mount(_ events: LoopEvents) async {
        let load = loader.reload()
        reportConfigProblems(load)
        if let mounted = mounts[events], mounted.generation == load.generation, !mounted.incomplete {
            if !load.config.servers.isEmpty { _ = await connect(load.config) }
            return
        }
        mounts[events]?.handles.forEach { $0.remove() }
        var handles: [LoopEvents.Handle] = []
        var unmounted = 0
        if !load.config.isEmpty {
            // 跑命令的规则不占 server:没有它就不连
            let connected = load.config.servers.isEmpty ? [] : await connect(load.config)
            for rule in load.config.rules {
                let key = "\(rule.event) \(rule.hookName)"
                // 跑命令的规则不用连 server,直接挂(ADR-0028 第 15 节)
                if case .mcpTool(let server, _, _) = rule.action, !connected.contains(server) {
                    unmounted += 1
                    let fresh: Bool = lock.withLock { reportedUnmounted.insert(key).inserted }
                    if fresh { announce("钩子 \(rule.hookName) 没挂上:「\(server)」没连上,下一轮再试") }
                    continue
                }
                _ = lock.withLock { reportedUnmounted.remove(key) }
                do {
                    handles.append(try events.on(rule.hookName, event: rule.event, caller: caller(for: rule)))
                } catch {
                    // 事件名解析的时候就校验过,走不到;真走到了让用户看见
                    announce("钩子 \(rule.hookName) 没挂上:\(error)")
                }
            }
        }
        mounts[events] = MountTable.MountRecord(generation: load.generation, handles: handles, incomplete: unmounted > 0)
    }

    /// /reload:重读 hooks.json。挂着的钩子不在这时摘——主 Agent 下一轮开头发现换了版再摘掉重挂,
    /// 在跑的运行握着开工时那份;干活 Agent 下一件任务用新表
    func reload() -> Report {
        let load = loader.reload()
        reportConfigProblems(load)
        return Report(rules: load.config.rules.count, problems: load.origin == .previous ? load.problems : [])
    }

    /// 现读 hooks.json,带回整份结果(设置页打开、保存后对一遍用,ADR-0038);没采用照 /reload 那样报出来
    func load() -> HookConfigLoad {
        let load = loader.reload()
        reportConfigProblems(load)
        return load
    }

    /// 现在生效的规则是第几版(不重读文件)
    var generation: Int { loader.currentGeneration }

    /// 盯住 hooks.json,文件被外部改了就自动重读一遍(2026-12-21):走与 /reload、设置页保存同一条 reload(),
    /// 有问题照旧经状态浮窗报。挂着的钩子不在这时换,口径同 /reload:主 Agent 下一轮开头、干活 Agent 下一件任务按新表重挂。
    /// 编辑器多是写临时文件再改名覆盖,盯文件本身的监听会在覆盖后失效,所以用盯目录的 ConfigFileWatcher(与入口配置同一个);
    /// ~/.vela 里事件日志这些写盘带来的目录动静,由 reload 里的换代兜住:内容没变版本就不动,钩子不重挂、问题不重报
    func startWatching(debounce: Duration = .milliseconds(50)) {
        let watcher = ConfigFileWatcher(files: [loader.url], debounce: debounce) { [weak self] in
            _ = self?.reload()
        }
        let previous: ConfigFileWatcher? = lock.withLock {
            defer { self.watcher = watcher }
            return self.watcher
        }
        previous?.stop()
        watcher.start()
    }

    /// 停止监视(应用退出)。停了之后到点的去抖回调自己发现已停,不再重读
    func stopWatching() {
        let watcher: ConfigFileWatcher? = lock.withLock {
            defer { self.watcher = nil }
            return self.watcher
        }
        watcher?.stop()
    }

    /// 设置页保存(ADR-0038):写文件,再重读一遍。挂着的钩子照旧在下一轮开头按新表换。
    /// 写成了回读进来的结果;没写成带回原因,文件没动
    func save(_ config: HookConfig) -> Result<HookConfigLoad, ConfigFileSaveError> {
        do {
            try loader.save(config)
        } catch let failure {
            return .failure(failure)
        }
        return .success(load())
    }

    /// 规则涉及的 server 连一次(连着的沿用)。没启动好的由客户端报(带退避)
    private func connect(_ config: HookConfig) async -> Set<String> {
        await client.connectForHooks(servers: config.servers.sorted(), config: mcpConfig)
    }

    private func caller(for rule: HookRule) -> LoopExternalCaller {
        // 跑命令的钩子由 HookCommand 包(ADR-0028 第 15 节);MCP 的调 server 上的工具
        switch rule.action {
        case .command(let command):
            return HookCommand.caller(rule: rule, command: command, runner: runner, announce: announce)
        case .mcpTool(let server, let tool, _):
            return mcpCaller(rule: rule, server: server, tool: tool)
        }
    }

    private func mcpCaller(rule: HookRule, server: String, tool: String) -> LoopExternalCaller {
        LoopExternalCaller(call: { [self] input in
            let arguments: JSONValue
            do {
                arguments = try HookInput.fill(rule.input ?? .object([:]), from: input)
            } catch {
                return Self.failed(rule, input: input, reason: "\(error)", announce: announce)
            }
            let reply: MCPHookReply
            do {
                reply = try await client.callHook(server: server, tool: tool, arguments: arguments,
                                                  within: rule.timeout, config: mcpConfig)
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                // 客户端只抛停止;别的错兜住,当这次失败
                return Self.failed(rule, input: input, reason: "\(error)", announce: announce)
            }
            if let text = reply.text { return text }
            return Self.failed(rule, input: input, reason: reply.problem ?? "没有回话", announce: announce)
        }, report: { [announce] problem in announce("钩子 \(rule.hookName)(\(rule.event)):\(problem)") })
    }

    /// 一次调用失败:报一条;规则写了「失败时拦下」且这个点拦得了,交回拦下的回包,否则没有结论。
    /// MCP 的钩子与跑命令的钩子走同一条(HookCommand 也用它)
    static func failed(_ rule: HookRule, input: JSONValue, reason: String,
                       announce: @Sendable (String) -> Void) -> String? {
        announce("钩子 \(rule.hookName)(\(rule.event))失败:\(reason)")
        guard rule.blockOnFailure else { return nil }
        return HookWire.blockReply(event: rule.event, reason: "钩子 \(rule.hookName) 失败:\(reason)", input: input)
    }

    /// hooks.json 没采用:合成一条提示,全文记日志(同一批问题只报一次,修好了下次再坏重新报)
    private func reportConfigProblems(_ load: HookConfigLoad) {
        guard load.origin == .previous else {
            lock.withLock { reportedConfigProblems = [] }
            return
        }
        let fresh: Bool = lock.withLock {
            defer { reportedConfigProblems = load.problems }
            return reportedConfigProblems != load.problems
        }
        guard fresh else { return }
        load.problems.forEach { DebugLog.write("钩子配置:\($0)") }
        let rest = load.problems.count > 1 ? "(另有 \(load.problems.count - 1) 处,见日志)" : ""
        announce("\(loader.fileName) 没有采用,沿用上一份有效的规则(启动时即「没有钩子」):\(load.problems[0])\(rest)")
    }
}

/// 各个事件实例上挂了什么。键弱引用:干活 Agent 的实例随任务销毁,条目跟着消失
private final class MountTable: @unchecked Sendable {
    final class MountRecord {
        let generation: Int
        let handles: [LoopEvents.Handle]
        /// 有规则因为 server 没连上没挂上(每轮开头再试)
        let incomplete: Bool

        init(generation: Int, handles: [LoopEvents.Handle], incomplete: Bool) {
            self.generation = generation
            self.handles = handles
            self.incomplete = incomplete
        }
    }

    private let lock = NSLock()
    private let table = NSMapTable<LoopEvents, MountRecord>(keyOptions: [.weakMemory, .objectPointerPersonality],
                                                            valueOptions: .strongMemory)

    subscript(_ events: LoopEvents) -> MountRecord? {
        get { lock.withLock { table.object(forKey: events) } }
        set { lock.withLock { table.setObject(newValue, forKey: events) } }
    }
}
