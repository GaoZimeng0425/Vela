import AgentCore
import Session
import StatusSurface
import SwiftUI

/// 步骤行、工具行、工具组头的尺寸(DESIGN.md「工具行与工具组」)
enum ActivityMetrics {
    /// 点得到的高度:苹果规范给 macOS 的最小控件是 20pt
    static let minHitHeight: CGFloat = 20
    /// 工具图标的格子(边长),与它到文字的空
    static let iconSlot: CGFloat = 16
    static let iconGap: CGFloat = 8
    /// 组头与第一步、步与步之间
    static let rowSpacing: CGFloat = 4
    /// 子行缩进到组头的文字底下
    static let childInset: CGFloat = iconSlot + iconGap
    /// 说明比动作再淡一档。再淡下去,浅色、黑桌面上就过不了 4.5:1(取 94% 时上屏量到 4.36,ADR-0027 第 14 节)
    static let detailOpacity = 0.96
}

/// 一步工具写什么:动作、说明、结果。任务卡的步骤行与对话里的工具行同一套,看的与读屏念的都从这里来
struct ActivityText: Equatable {
    let tool: String
    let phase: ToolPhase
    /// 行首的动作,结果由它自己说:「正在执行」「已执行」「执行失败」「未执行」
    let action: String
    /// 这一步在做什么
    let detail: String
    /// 没成、没跑的原因
    let reason: String?

    init(step: ChatFeed.TaskEntry.Step) {
        tool = step.tool
        phase = step.phase
        action = ToolActivity.phrase(of: step.tool, step.phase)
        // 认不出的工具,动作里已经带着它的名字
        detail = step.explanation == ToolActivity.fallback(toolName: step.tool) ? "" : step.explanation
        reason = step.reason.flatMap(Self.bare)
    }

    /// 主 Agent 的工具行;别的行没有
    init?(tool kind: ChatFeed.Kind) {
        guard case .tool(_, let name, let summary, let status) = kind else { return nil }
        let state: ChatFeed.TaskEntry.Step.State
        let note: String
        switch status {
        case .running: (state, note) = (.running, "")
        case .ok: (state, note) = (.ok, "")
        case .failed(let why): (state, note) = (.failed, ToolActivity.line(why))
        }
        self.init(step: .init(tool: name, note: note, callID: nil, detail: summary, state: state))
    }

    /// 行尾的红叉:执行失败、未执行
    var isBad: Bool { phase == .failed || phase == .refused }
    /// 行尾的灰字:只读的查找命令没找到东西
    var trailing: String { phase == .noMatch ? ToolActivity.noMatch : "" }
    /// 「动作 说明」一句
    var line: String { detail.isEmpty ? action : "\(action) \(detail)" }

    /// 读屏念的一句:动作(结果在里面)、说明、无结果、原因、展开没有(`expanded` 为 nil 是点不开的行)
    func spoken(expanded: Bool?) -> String {
        [action, detail, trailing, reason ?? "", expanded.map { $0 ? "已展开" : "已收起" } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ",")
    }

    /// 动作已经说了没成、没跑,原因里开头的那个词不重复
    private static func bare(_ reason: String) -> String? {
        let prefix = ["失败:", "\(ToolActivity.refused):"].first { reason.hasPrefix($0) } ?? ""
        let rest = reason.dropFirst(prefix.count)
        return rest.isEmpty || rest == ToolActivity.refused ? nil : String(rest)
    }

    /// 工具的图标:静态的,在跑时也不换
    var symbol: String { Self.symbols[tool] ?? "wrench.and.screwdriver" }

    private static let symbols = [
        "run_script": "terminal", "wait_script": "terminal", "stop_script": "terminal",
        "look": "eye", "read_image": "photo", "list_apps": "square.grid.2x2",
        "web_search": "magnifyingglass", "web_fetch": "globe",
        "open_app": "macwindow", "quit_app": "xmark.square", "run_shortcut": "square.stack.3d.up",
        "find_control": "magnifyingglass", "search_history": "magnifyingglass",
        "click": "cursorarrow.click", "type_text": "keyboard", "press_key": "keyboard", "scroll": "arrow.up.and.down",
        "dispatch_task": "checklist", ToolActivity.noticeStep: "bubble.left",
        ToolActivity.waitStep: "hourglass",
        "stop_task": "stop.circle", "edit_memory": "square.and.pencil", "save_note": "square.and.pencil", "load_skill": "book",
        ToolLoading.toolName: "shippingbox",
        "ask_user": "questionmark.bubble",
        "read_file": "doc.text", "edit_file": "pencil", "delete_file": "trash", "move_file": "folder", "search_files": "magnifyingglass",
    ]
}

/// 一步一行:工具图标、动作、说明(放不下截断,悬停看全),没做成的行尾留一个红叉,没找到的写「无结果」,
/// 走完了的行尾可以再带耗时。字不染色。点得开的行(`isActive`)悬停时字亮到主色,原因点开看;点不开的在下面写原因
struct ActivityLine: View {
    let text: ActivityText
    var isActive = false
    /// 行尾的耗时(ADR-0059 第二批):走完了才给,不给不写
    var duration: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ActivityRow(symbol: text.symbol) {
                SweepingText(text: text.action, isOn: text.phase == .running).fontWeight(.medium).layoutPriority(1)
                Text(text.detail).opacity(ActivityMetrics.detailOpacity)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help([text.detail, text.reason ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
                if text.isBad { ActivityFailureMark() }
                if !text.trailing.isEmpty { Text(text.trailing).fixedSize() }
                if let duration { Text(duration).fixedSize() }
            }
            if !isActive, let reason = text.reason {
                Text(reason).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, ActivityMetrics.childInset)
            }
        }
        .font(DesignTokens.Typography.body)
        .modifier(HoverBrightenedText(hover: isActive ? SurfaceColors.text : SurfaceColors.secondaryText))
        .contentShape(Rectangle())
    }
}

/// 行尾的红叉:执行失败、未执行。读屏不念它,动作已经说了
struct ActivityFailureMark: View {
    var body: some View {
        Image(systemName: "xmark").font(DesignTokens.Typography.iconXs).foregroundStyle(SurfaceColors.red).accessibilityHidden(true)
    }
}

/// 图标加文字的一行:步骤行、组头与统计都按它排,左缘与高度才对得齐
struct ActivityRow<Content: View>: View {
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: ActivityMetrics.iconGap) {
            Image(systemName: symbol).font(DesignTokens.Typography.iconSm)
                .frame(width: ActivityMetrics.iconSlot, height: ActivityMetrics.iconSlot)
                .accessibilityHidden(true)
            content.lineLimit(1)
        }
        .frame(minHeight: ActivityMetrics.minHitHeight)
    }
}

/// 在跑的那一步:一道亮从动作的字上扫过去(照 ZCode)。系统开了「减弱动态效果」就是普通的字
struct SweepingText: View {
    let text: String
    let isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isOn, !reduceMotion {
            Text(text).overlay {
                SweepLight(color: SurfaceColors.text)
                    .mask { Text(text) }
                    .accessibilityHidden(true)
            }
        } else {
            Text(text)
        }
    }
}

/// 扫光的那一道亮:从左边之外走到右边之外,一遍一遍地扫。用的地方自己遮成字或骨架的形状
struct SweepLight: View {
    let color: Color

    /// 扫一遍多久(DESIGN.md「动效」)
    private static let period: TimeInterval = 1.6
    private static let frame: TimeInterval = 1 / 30

    var body: some View {
        OnScreenTimeline(interval: Self.frame) { date in
            let turn = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period) / Self.period
            let center = turn * 2 - 0.5
            LinearGradient(colors: [.clear, color, .clear],
                           startPoint: UnitPoint(x: center - 0.5, y: 0.5), endPoint: UnitPoint(x: center + 0.5, y: 0.5))
        }
    }
}
