import Foundation
import Observation
import Session
import StatusSurface
import SwiftUI

/// 今天是哪一天:消息下面的时间照它写「14:32」还是「昨天 14:32」。过了零点、改了系统时钟或时区才更新,平时不动,
/// 开着的窗口自己跟着改
@MainActor @Observable
final class DayClock {
    static let shared = DayClock()

    private(set) var now: Date
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init(timeZone: TimeZone = .autoupdatingCurrent, center: NotificationCenter = .default, read: @escaping @MainActor () -> Date = { Date() }) {
        self.timeZone = timeZone
        self.center = center
        now = read()
        observers = [Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.now = read() }
            }
        }
    }

    isolated deinit { observers.forEach(center.removeObserver) }

    func label(_ time: Date) -> String { MessageTime.label(time, now: now, timeZone: timeZone) }
}

/// 气泡下面那一行:标记、来源(「语音」「手机」)、「已打断」、时间,从左到右,中间用「·」隔开。
/// 时间总在最右,标记摘掉时它不挪
struct MessageFootnote: View {
    var mark: ChatFeed.InputMark?
    /// 这句话的来源:语音标「语音」、手机标「手机」,打字与其他不标(ADR-0059 第一批)
    var source: ChatFeed.Source?
    /// 被打断的半句回复:标「已打断」(ADR-0059 第二批)。运行器另外出的那行「已打断」提示不进日志,
    /// 重启、切回旧对话之后只剩这个标记
    var interrupted = false
    let time: Date?
    let days: DayClock

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Self.strut.fixedSize().frame(width: 0).hidden() // 只撑高:有没有图标、有没有「昨天」,这一行一样高
            if let mark { MessageMark(mark: mark) }
            if mark != nil, tag != nil || interrupted || time != nil { FootnoteDot() }
            if let tag { FootnoteTag(text: tag.text, symbol: tag.symbol) }
            if tag != nil, interrupted || time != nil { FootnoteDot() }
            if interrupted { FootnoteTag(text: "已打断", symbol: "exclamationmark.circle") }
            if interrupted, time != nil { FootnoteDot() }
            if let time { Text(days.label(time)) }
        }
        .footnoteStyle()
    }

    /// 还没写完的回复:时间没有,位置先占着,写完时别的东西不动
    static var placeholder: some View { strut.hidden().footnoteStyle() }

    /// 这一行里最高的一样:带话筒图标的中文字
    private static var strut: some View { FootnoteTag(text: "昨天 00:00", symbol: "mic.fill") }

    /// 来源长什么样:语音与手机出,打字与其他来源不标。两枚标记同一种字号与图标档,这一行一样高
    static func tag(of source: ChatFeed.Source) -> (text: String, symbol: String)? {
        switch source {
        case .voice: ("语音", "mic.fill")
        case .phone: ("手机", "iphone")
        case .text, .webhook, .schedule, .task, .plugin: nil
        }
    }

    private var tag: (text: String, symbol: String)? {
        source.flatMap(Self.tag(of:))
    }
}

/// 图标加字。不用 Label:它给图标留的格子宽,与「·」挤在一行里分不清谁跟谁,量宽时又少算这一截,字会被截掉
struct FootnoteTag: View {
    let text: String
    let symbol: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
        }
    }
}

/// 插队标记:图标加字
struct MessageMark: View {
    let mark: ChatFeed.InputMark

    var body: some View {
        FootnoteTag(text: mark.labelName, symbol: mark == .unprocessed ? "exclamationmark.circle" : "clock")
    }
}

/// 同一行里两样之间的「·」;读屏不念
struct FootnoteDot: View {
    var body: some View { Text("·").padding(.horizontal, 4).accessibilityHidden(true) }
}

extension View {
    /// 叠在附注那一行旁边的动作:高按那一行算,与它竖向居中;20 点的按钮上下超出的不进布局,出与不出相邻的内容不动
    func besideFootnote(height: CGFloat) -> some View { frame(height: height) }

    /// 消息的附注(时间、来源、标记)一个字号、一个灰,不折行
    func footnoteStyle() -> some View {
        font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText).lineLimit(1).fixedSize()
    }
}
