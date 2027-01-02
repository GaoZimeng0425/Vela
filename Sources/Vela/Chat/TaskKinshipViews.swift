import Session
import StatusSurface
import SwiftUI

/// 在等派出去的回来:收着时占「当前这一步」那一行,浮窗里排在最新一步之下
struct TaskWaitingLine: View {
    let kinship: TaskKinship

    var body: some View {
        if let line = kinship.waitingLine {
            ActivityRow(symbol: "hourglass") { Text(line).truncationMode(.tail) }
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.secondaryText)
                .help(TaskKinship.hint(kinship.awaited ?? []))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line)
        }
    }
}

/// 自己结束了、派出去的还有没做完的:一句话加「停止这 N 件」。一行放不下时按钮换到下一行,按钮上的字不截
struct TaskLeftoverLine: View {
    let kinship: TaskKinship
    /// 没接停止时只写那句话
    let stop: (() -> Void)?
    /// 在任务卡上:和别的小字一样缩进一级,那句话已并进标题那一句、读屏不再念(浮窗里两样都不要)
    var onCard = true

    var body: some View {
        if let leftover = kinship.leftover {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ActivityMetrics.iconGap) {
                    // 这一版要的最小宽度是件数那半句加「:…」:名字放得下多少写多少
                    Text(leftover.count + ":…").lineLimit(1).fixedSize().hidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) { sentence(leftover.line) }
                    button
                }
                VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
                    sentence(leftover.line)
                    button
                }
            }
            .font(DesignTokens.Typography.body)
            .padding(.leading, onCard ? ActivityMetrics.childInset : 0)
        }
    }

    private func sentence(_ text: String) -> some View {
        Text(text).lineLimit(1).truncationMode(.tail).foregroundStyle(SurfaceColors.secondaryText)
            .help(TaskKinship.hint(kinship.unfinished))
            .accessibilityHidden(onCard)
    }

    @ViewBuilder
    private var button: some View {
        if let stop {
            Button(action: stop) {
                Text(kinship.stopLeftoverTitle).font(DesignTokens.Typography.label).lineLimit(1).fixedSize()
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .frame(minHeight: ActivityMetrics.minHitHeight)
                    .contentShape(Capsule())
            }
            .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover))
            .foregroundStyle(SurfaceColors.text)
        }
    }
}

/// 任务卡上的一行小字:由谁派出、接连派出多少件。已并进标题那一句,读屏不再念
struct TaskKinshipCaption: View {
    let text: String?
    var hint: String?

    var body: some View {
        if let text {
            Text(text).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                .lineLimit(1).truncationMode(.tail)
                .help(hint ?? text)
                .padding(.leading, ActivityMetrics.childInset)
                .accessibilityHidden(true)
        }
    }
}

/// 展开后的「它派出的 N 件」:直接下级一件一行,状态在前
struct TaskSpawnedList: View {
    let kinship: TaskKinship

    var body: some View {
        if let title = kinship.sectionTitle {
            VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
                Text(title).font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
                ForEach(kinship.listed) { item in
                    HStack(alignment: .firstTextBaseline, spacing: ActivityMetrics.iconGap) {
                        stageColumn(item.stage)
                        Text(item.name).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.text)
                            .lineLimit(1).truncationMode(.tail)
                    }
                    .help(item.fullName)
                    .accessibilityElement(children: .combine)
                }
                if let more = kinship.moreLine {
                    Text(more).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                }
            }
        }
    }

    /// 状态那一列按最宽的状态名留宽,名字的左缘才齐;宽度跟着字号走
    private func stageColumn(_ stage: ChatFeed.TaskEntry.Stage) -> some View {
        ZStack(alignment: .leading) {
            ForEach(ChatFeed.TaskEntry.Stage.allCases, id: \.self) { Text($0.title).hidden() }
            Text(stage.title)
        }
        .font(DesignTokens.Typography.caption)
        .foregroundStyle(SurfaceColors.secondaryText)
        .fixedSize()
    }
}
