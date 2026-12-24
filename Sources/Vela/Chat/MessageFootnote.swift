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

/// 气泡下面那一行:标记、「语音」、时间,从左到右,中间用「·」隔开。时间总在最右,标记摘掉时它不挪
struct MessageFootnote: View {
    var mark: ChatFeed.InputMark?
    var isVoice = false
    let time: Date?
    let days: DayClock

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Self.strut.fixedSize().frame(width: 0).hidden() // 只撑高:有没有图标、有没有「昨天」,这一行一样高
            if let mark { MessageMark(mark: mark) }
            if mark != nil, isVoice || time != nil { FootnoteDot() }
            if isVoice { FootnoteTag(text: "语音", symbol: "mic.fill") }
            if isVoice, time != nil { FootnoteDot() }
            if let time { Text(days.label(time)) }
        }
        .footnoteStyle()
    }

    /// 还没写完的回复:时间没有,位置先占着,写完时别的东西不动
    static var placeholder: some View { strut.hidden().footnoteStyle() }

    /// 这一行里最高的一样:带话筒图标的中文字
    private static var strut: some View { FootnoteTag(text: "昨天 00:00", symbol: "mic.fill") }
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
    /// 消息的附注(时间、来源、标记)一个字号、一个灰,不折行
    func footnoteStyle() -> some View {
        font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText).lineLimit(1).fixedSize()
    }
}
