import AgentCore
import Foundation
import Plugins

/// 设置页看得到、动得了的插件(ADR-0045 第 9 条)。`PluginMounting` 实现;界面预览与测试给假的。
/// 每个动作做完就生效,不用再 /reload
protocol PluginControlling: Sendable {
    func overview() async -> [PluginRepositoryInfo]
    /// 任何一个插件的状态、开关、参数变了来一次;收到就重取 `overview`。日志不算
    func changes() -> AsyncStream<Void>
    /// 加一个仓库:GitHub 地址或本机文件夹。只下载、登记,里面的插件都关着,不运行任何东西
    func add(_ address: String) async -> Result<PluginRepositoryChange, PluginControlError>
    /// GitHub 的拉最新的一份,本机文件夹的重新读一遍;参数与 data 留着
    func update(_ repository: PluginRepositoryID) async -> Result<PluginRepositoryChange, PluginControlError>
    /// 停掉里面的插件,连同参数、钥匙串里的密钥一起删;本机文件夹本身不动
    func remove(_ repository: PluginRepositoryID) async -> Result<Void, PluginControlError>
    /// 开着的关、关着的开。`review` 不是 nil 的不能直接开,先经 `save` 认可
    func setEnabled(_ enabled: Bool, plugin: String) async -> Result<Void, PluginControlError>
    func save(_ edit: PluginEdit, plugin: String) async -> Result<Void, PluginControlError>
    func restart(_ plugin: String) async
    /// 最近打印的几行,已经抹过密钥
    func log(of plugin: String) async -> [String]
}

/// 一个仓库:GitHub 上的 owner/repo,或本机的一个文件夹
enum PluginRepositoryID: Hashable, Sendable {
    case github(String)
    case folder(String)
}

struct PluginRepositoryInfo: Sendable, Equatable, Identifiable {
    let id: PluginRepositoryID
    let title: String
    /// GitHub 的:现在这一份的提交号;本机文件夹没有
    let commit: String?
    let plugins: [PluginInfo]
}

/// 列表里的一个插件,连同它的详情
struct PluginInfo: Sendable, Equatable, Identifiable {
    /// 插件名
    let id: String
    let title: String
    let version: String?
    let summary: String
    let enabled: Bool
    let state: PluginState
    /// 清单读不出、文件夹不见了这类:开不了,原因给用户看
    let problem: String?
    /// false = 插件没坏,只是没有 Vela 能用的东西,或带的是 MCP 或 skill(归「Agent 配置」管);`problem` 里有原因。列表把它们收成一行
    let isUsable: Bool
    /// 开之前要先给用户看一眼的原因;nil = 不用看,直接开关
    let review: PluginReview?
    /// 现在这份清单要跑的东西的指纹;认可时原样带回来。清单读不出是 nil
    let fingerprint: String?
    /// 一直运行的命令,参数写全
    let commands: [String]
    let actions: [PluginActionInfo]
    /// 按清单里写的顺序
    let parameters: [PluginParameter]
    /// 填过的值;敏感的不在这里,只在 `stored` 里有名字
    let values: [String: PluginValue]
    let stored: Set<String>
    let reportInstruction: String?
    /// 哪些 agent 能用它
    let agents: [String]
    /// 起得来、但有一部分做不到;没套上沙箱也写在这里
    let notes: [String]
    /// 现在这份定义的指纹(`ConsentDefinitions`);放宽权限时原样带回来,对不上不认
    var definition = ""
}

enum PluginReview: Sendable, Equatable {
    /// 没认可过要跑的命令
    case firstOpen
    /// 认可过,但现在要跑的命令和那一份不一样了
    case commandsChanged
}

struct PluginActionInfo: Sendable, Equatable {
    let name: String
    let summary: String
    let suggested: PluginPermission?
    /// 现在按哪一种算:用户选的,没选过按作者建议
    var permission: ActionPermission = .follow
    /// 名字像发送、删除这类:跟随权限档时每次都问
    var highRisk = false
}

/// 详情里点「保存」或「打开」交上来的
struct PluginEdit: Sendable, Equatable {
    /// 不敏感的参数,整份替换
    var values: [String: PluginValue]
    /// 敏感参数里这次新填的;没动过的不在里面,原来那份留着
    var secrets: [String: String] = [:]
    /// 敏感参数里要清空的
    var cleared: Set<String> = []
    var reportInstruction: String?
    var agents: [String]
    /// 用户看过并点了「打开」:他看到的那一份的 `fingerprint`。和现在的对得上才记下并打开;nil = 只保存
    var approves: String?
    /// 这次改了权限的动作(动作名 → 选法);没动的不在里面
    var permissions: [String: ActionPermission] = [:]
    /// 改权限时看到的那一份的 `definition`
    var definition: String?

    /// 有放宽的:这种不能落到没看过的动作上
    var loosens: Bool { permissions.values.contains(where: \.loosens) }
}

extension ActionPermission {
    /// 直接允许、跟随是放宽;每次都问、不允许是收紧
    var loosens: Bool { self == .allow || self == .follow }
}

/// 加、更新仓库之后给用户看的一句
struct PluginRepositoryChange: Sendable, Equatable {
    let id: PluginRepositoryID
    var added: [String] = []
    /// 仓库里没有了的
    var missing: [String] = []
    /// 没登记上的:插件名(或目录名)→ 原因
    var skipped: [String: String] = [:]
    /// 要跑的命令变了,先关上等用户再看一眼的
    var paused: [String] = []
    var alreadyLatest = false
}

struct PluginControlError: Error, Equatable {
    let message: String
}
