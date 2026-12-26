import Foundation
import Plugins

/// 插件行上那一句状态(插件设计 f.1 的表)。状态一律有字,颜色只是陪衬
struct PluginStatusText: Equatable {
    enum Tone: Equatable {
        case quiet, good, attention, bad
    }

    let text: String
    let tone: Tone

    init(_ text: String, _ tone: Tone) {
        self.text = text
        self.tone = tone
    }

    /// 拉起不到这么久,只说「正在启动」
    static let startingWindow: TimeInterval = 10

    static func of(_ plugin: PluginInfo, now: Date) -> PluginStatusText {
        if let problem = plugin.problem { return PluginStatusText(problem, .bad) }
        switch plugin.review {
        case .firstOpen: return PluginStatusText("没打开过", .quiet)
        case .commandsChanged: return PluginStatusText("要跑的命令变了,打开看一眼", .attention)
        case nil: break
        }
        // 关着又缺参数的,后台给的就是 needsConfig:先认它,否则会一直显示「正在停止」
        if case .needsConfig(let missing) = plugin.state { return needsParameters(missing.count) }
        guard plugin.enabled else {
            return plugin.state == .off ? PluginStatusText("已关闭", .quiet) : PluginStatusText("正在停止…", .quiet)
        }
        switch plugin.state {
        case .off: return PluginStatusText("正在启动…", .quiet)
        case .needsConfig(let missing): return needsParameters(missing.count)
        case .launched(let at, let lostAt): return launched(plugin, at: at, lostAt: lostAt, now: now)
        case .connected:
            let tools = plugin.actions.filter(\.isOffered).count
            return PluginStatusText(tools > 0 ? "已接入 · \(tools) 个工具" : "已接入", .good)
        case .failed(let failure): return failed(failure, now: now)
        }
    }

    /// 这句话接下来怎么变。一个仓库能有几十行,不会变的不挂定时器
    enum Pace: Equatable {
        case still
        case once(Date)
        case everySecond
    }

    static func pace(of plugin: PluginInfo, now: Date) -> Pace {
        guard plugin.enabled, plugin.problem == nil, plugin.review == nil else { return .still }
        switch plugin.state {
        case .failed(let failure): return failure.retryAt == nil ? .still : .everySecond
        case .launched(let at, nil):
            // 多给一点:正好落在边界上时浮点误差会让它还算「正在启动」
            let settled = at.addingTimeInterval(startingWindow + 0.1)
            return now < settled ? .once(settled) : .still
        default: return .still
        }
    }

    private static func needsParameters(_ count: Int) -> PluginStatusText {
        PluginStatusText("还差 \(count) 个必填参数", .attention)
    }

    private static func launched(_ plugin: PluginInfo, at: Date, lostAt: Date?, now: Date) -> PluginStatusText {
        if let lostAt { return PluginStatusText("断开了(\(clock(lostAt))),进程还在", .attention) }
        if now.timeIntervalSince(at) < startingWindow { return PluginStatusText("正在启动…", .quiet) }
        // 只报事的好几天没事可报是常事,不算要人留意
        if plugin.actions.isEmpty { return PluginStatusText("在运行,还没报过事", .quiet) }
        return PluginStatusText("已启动,还没接入", .attention)
    }

    private static func failed(_ failure: PluginFailure, now: Date) -> PluginStatusText {
        guard let retryAt = failure.retryAt else { return PluginStatusText("停下了:\(failure.reason)", .bad) }
        let seconds = max(0, Int(retryAt.timeIntervalSince(now).rounded(.up)))
        return PluginStatusText("退出了(\(failure.reason)),\(seconds) 秒后重启,第 \(failure.attempt) 次", .bad)
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(.verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                                 timeZone: .current, calendar: .current))
    }
}

extension PluginActionInfo {
    /// 作者建议每次都问、不允许的,这一版还做不到,不给 agent
    var isOffered: Bool { suggested != .ask && suggested != .deny }
}

extension PluginInfo {
    /// 必填、没默认值、还没填的
    var missingRequired: [PluginParameter] {
        parameters.filter { parameter in
            guard parameter.required, (parameter.defaultValue?.text ?? "").isEmpty else { return false }
            return parameter.sensitive ? !stored.contains(parameter.key) : (values[parameter.key]?.text ?? "").isEmpty
        }
    }

    /// Vela 用不了、又没开着:收起来
    var isSetAside: Bool { !isUsable && !enabled }

    /// 拨开开关时要先弹出它的弹窗:没认可过命令,或还差参数(存过钥匙串、现在没了的也算)
    var needsDialogToEnable: Bool {
        if case .needsConfig = state { return true }
        return review != nil || !missingRequired.isEmpty
    }
}
