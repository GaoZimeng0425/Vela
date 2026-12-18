import AppKit
import Foundation
import Testing
import TestWaits
@testable import EventCore
@testable import Vela

/// 只恢复一次的 continuation(到点与取消两条路谁先到谁恢复)
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    func set(_ continuation: CheckedContinuation<Void, Never>) {
        let early = lock.withLock { () -> Bool in
            if resumed { return true }
            self.continuation = continuation
            return false
        }
        if early { continuation.resume() }
    }

    func resume() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !resumed else { return nil }
            resumed = true
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}

/// 手拨的闹钟:记下拨到哪,测试自己决定什么时候「到点」
@MainActor
final class ManualTimer: ScheduleTimer {
    private(set) var armedAt: Date?
    private var fire: (@MainActor () -> Void)?

    func arm(at date: Date?, fire: @escaping @MainActor () -> Void) {
        armedAt = date
        self.fire = date == nil ? nil : fire
    }

    func ring() {
        fire?()
    }
}

/// 定时入口(第 8 步 8b):到点发事件、只补最近一次、6 小时宽限、首次见到之前不补、靠事件 id 去重
@MainActor
@Suite("ScheduleSource", .timeLimit(.minutes(1)))
struct ScheduleSourceTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private let brief = ScheduleTrigger(name: "brief", title: "早报", instruction: "整理今天的日程",
                                        spec: .daily(hour: 9, minute: 0, weekdays: []))

    /// 一套测试夹具:可拨的时钟、手拨闹钟、记录交出的事件(deliver 结果可控)、记录错过的
    @MainActor
    final class Rig {
        var now: Date
        let timer = ManualTimer()
        var delivered: [SourceEvent] = []
        /// hub 怎么回:收下(记进 delivered)、重复、拒收
        var answer = Answer.recorded
        enum Answer { case recorded, duplicate, refused }
        /// 按事件定 hub 怎么回(给了就不看 answer)
        var answerFor: ((SourceEvent) -> Answer)?
        /// 每次交 hub 的事件 id(不论 hub 怎么回)
        var attempts: [String] = []
        /// 交出时顺手做的事(测试在交 hub 的当口换配置)
        var onDeliver: (@MainActor (SourceEvent) -> Void)?
        var missed: [ScheduleSource.Missed] = []
        let state: ScheduleState
        lazy var source = ScheduleSource(
            state: state, calendar: calendar, now: { [unowned self] in self.now }, timer: timer,
            deliver: { [unowned self] event in
                onDeliver?(event)
                self.attempts.append(event.id)
                switch self.answerFor?(event) ?? self.answer {
                case .recorded:
                    self.delivered.append(event)
                    return .recorded(SubscriberEvent(event, source: "schedule", seq: self.delivered.count,
                                                     recordedAt: 0, hops: 0, rootSeq: self.delivered.count))
                case .duplicate: return .duplicate
                case .refused: return .refused
                }
            },
            onMissed: { [unowned self] in self.missed.append($0) })
        private let calendar: Calendar

        init(now: Date, calendar: Calendar, state: ScheduleState = ScheduleState(url: nil)) {
            self.now = now
            self.calendar = calendar
            self.state = state
        }
    }

    @Test("第一次见到之前的点不补;拨到下一个点,到点发一条、不算补发,再拨到下一天")
    func firesAtSlot() async {
        let rig = Rig(now: date("2026-12-14T02:00:00Z"), calendar: calendar)  // 当地 10:00,今天 09:00 已过
        _ = await TestWaits.finished(rig.source.update([brief]))
        #expect(rig.delivered.isEmpty && rig.missed.isEmpty)
        #expect(rig.timer.armedAt == date("2026-12-15T01:00:00Z"))
        rig.now = date("2026-12-15T01:00:00Z").addingTimeInterval(0.3)  // 闹钟毫秒级的晚
        rig.timer.ring()
        _ = await TestWaits.finished(rig.source.refresh())  // 排在到点那一遍之后:等它做完
        #expect(rig.delivered.count == 1)
        let event = rig.delivered[0]
        #expect(event.id == "brief@2026-12-15T01:00:00Z" && event.type == "schedule.brief" && event.summary == "早报")
        #expect(event.occurredAt == date("2026-12-15T01:00:00Z").timeIntervalSince1970)
        #expect(event.body == .object(["name": .string("brief"), "instruction": .string("整理今天的日程"),
                                       "scheduledAt": .string("2026-12-15T09:00:00+08:00"), "late": .bool(false)]))
        #expect(rig.timer.armedAt == date("2026-12-16T01:00:00Z"))
        // 同一时刻再看一遍:已处理,不再发
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.count == 1)
    }

    @Test("睡过了 09:00、10:00 醒来:补发一次(late、标题加补发);错过好几天也只补最近一次")
    func catchesUpLatestOnly() async {
        let rig = Rig(now: date("2026-12-10T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        #expect(rig.delivered.count == 0)
        rig.now = date("2026-12-14T02:00:00Z")  // 中间错过 10 日到 14 日每天 09:00
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.map(\.id) == ["brief@2026-12-14T01:00:00Z"])
        #expect(rig.delivered[0].summary == "早报(补发)")
        if case .object(let body) = rig.delivered[0].body { #expect(body["late"] == .bool(true)) }
        #expect(rig.missed.isEmpty)
    }

    @Test("晚了超过 6 小时:不补,交一条「错过」,只交一次")
    func beyondGrace() async {
        let rig = Rig(now: date("2026-12-13T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        rig.now = date("2026-12-14T07:00:01Z")  // 09:00 之后 6 小时又 1 秒
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.isEmpty)
        #expect(rig.missed == [ScheduleSource.Missed(trigger: brief, slot: date("2026-12-14T01:00:00Z"))])
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.missed.count == 1)
        // 恰好 6 小时还补
        let edge = Rig(now: date("2026-12-13T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(edge.source.update([brief]))
        edge.now = date("2026-12-14T07:00:00Z")
        _ = await TestWaits.finished(edge.source.refresh())
        #expect(edge.delivered.count == 1 && edge.missed.isEmpty)
    }

    @Test("hub 拒收:不记已处理,退避 60、120、240 秒重试,封顶到下一个点;收下后复位;重复:记已处理")
    func refusedAndDuplicate() async {
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        rig.now = date("2026-12-14T01:00:00Z")
        rig.answer = .refused
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.isEmpty)
        #expect(rig.timer.armedAt == date("2026-12-14T01:01:00Z"))
        rig.now = date("2026-12-14T01:01:00Z")
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.timer.armedAt == date("2026-12-14T01:03:00Z"))  // 120 秒
        rig.now = date("2026-12-14T01:03:00Z")
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.timer.armedAt == date("2026-12-14T01:07:00Z"))  // 240 秒
        rig.answer = .recorded
        rig.now = date("2026-12-14T01:07:00Z")  // 时钟只往前走
        rig.timer.ring()
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.map(\.id) == ["brief@2026-12-14T01:00:00Z"])
        #expect(rig.timer.armedAt == date("2026-12-15T01:00:00Z"))

        let dup = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(dup.source.update([brief]))
        dup.now = date("2026-12-14T01:00:00Z")
        dup.answer = .duplicate  // 复位后的重复
        _ = await TestWaits.finished(dup.source.refresh())
        #expect(dup.state.handledThrough("brief") == date("2026-12-14T01:00:00Z"))
        #expect(dup.timer.armedAt == date("2026-12-15T01:00:00Z"))
    }

    @Test("退避独立:一项被拒、另一项照常到点,被拒的那项只在自己的重试时刻重交")
    func backoffIndependent() async {
        let inbox = ScheduleTrigger(name: "inbox", title: nil, instruction: "看收件箱", spec: .every(minutes: 5))
        let rig = Rig(now: date("2026-12-14T00:58:00Z"), calendar: calendar)
        rig.answerFor = { $0.type == "schedule.brief" ? .refused : .recorded }
        _ = await TestWaits.finished(rig.source.update([brief, inbox]))
        rig.now = date("2026-12-14T01:00:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                      // brief 被拒(重试 01:01),inbox 收下
        #expect(rig.attempts == ["brief@2026-12-14T01:00:00Z", "inbox@2026-12-14T01:00:00Z"])
        #expect(rig.timer.armedAt == date("2026-12-14T01:01:00Z"))
        rig.now = date("2026-12-14T01:00:30Z")
        _ = await TestWaits.finished(rig.source.refresh())                      // 别的原因叫醒:brief 没到重试时刻,不交
        #expect(rig.attempts.count == 2)
        #expect(rig.timer.armedAt == date("2026-12-14T01:01:00Z"))
        rig.now = date("2026-12-14T01:01:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                      // 到了:重交,再等 120 秒
        #expect(rig.attempts.count == 3 && rig.attempts.last == "brief@2026-12-14T01:00:00Z")
        #expect(rig.timer.armedAt == date("2026-12-14T01:03:00Z"))
        rig.now = date("2026-12-14T01:05:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                      // inbox 到点;brief 的 01:03 已过,一起重交
        #expect(rig.attempts.suffix(2) == ["brief@2026-12-14T01:00:00Z", "inbox@2026-12-14T01:05:00Z"])
    }

    @Test("被拒后睡过 6 小时以上:错过的点作罢,过时的重试不留,闹钟不拨到过去")
    func staleRetryAfterSleep() async {
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        rig.now = date("2026-12-14T01:00:00Z")
        rig.answer = .refused
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.timer.armedAt == date("2026-12-14T01:01:00Z"))
        rig.now = date("2026-12-14T08:00:00Z")
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.missed.map(\.slot) == [date("2026-12-14T01:00:00Z")])
        #expect(rig.timer.armedAt == date("2026-12-15T01:00:00Z"))
        #expect(rig.timer.armedAt.map { $0 > rig.now } == true)
    }

    @Test("被拒后换了时间表(最近的点不晚于新的第一次见到):过时的重试不留,闹钟不拨到过去")
    func staleRetryAfterSpecChange() async {
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        rig.now = date("2026-12-14T01:00:00Z")
        rig.answer = .refused
        _ = await TestWaits.finished(rig.source.refresh())
        rig.now = date("2026-12-14T01:05:00Z")
        let earlier = ScheduleTrigger(name: "brief", title: "早报", instruction: "整理今天的日程",
                                      spec: .daily(hour: 8, minute: 30, weekdays: []))
        _ = await TestWaits.finished(rig.source.update([earlier]))
        #expect(rig.delivered.isEmpty)
        #expect(rig.timer.armedAt == date("2026-12-15T00:30:00Z"))
        #expect(rig.timer.armedAt.map { $0 > rig.now } == true)
    }

    @Test("交付期间越过一个点:闹钟按本遍开始算,越过的那个点照样补发")
    func slotPassedDuringDelivery() async {
        let minute = ScheduleTrigger(name: "tick", title: nil, instruction: "看一眼", spec: .every(minutes: 1))
        let rig = Rig(now: date("2026-12-14T00:00:30Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([minute]))
        rig.now = date("2026-12-14T00:01:00Z")
        rig.onDeliver = { [unowned rig] _ in rig.now = date("2026-12-14T00:02:30Z") }
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.timer.armedAt == date("2026-12-14T00:02:00Z"))  // 已不晚于现在:立即再看
        rig.onDeliver = nil
        rig.timer.ring()
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.map(\.id) == ["tick@2026-12-14T00:01:00Z", "tick@2026-12-14T00:02:00Z"])
        #expect(rig.timer.armedAt == date("2026-12-14T00:03:00Z"))
    }

    @Test("退避封顶到下一个点;到了下一个点换成新的点、退避从 60 秒起;配置清空不拨重试")
    func backoffCappedAndReset() async {
        let every = ScheduleTrigger(name: "inbox", title: nil, instruction: "看收件箱", spec: .every(minutes: 5))
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([every]))
        rig.answer = .refused
        rig.now = date("2026-12-14T00:05:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                     // 等 60
        rig.now = date("2026-12-14T00:06:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                     // 等 120 → 00:08
        rig.now = date("2026-12-14T00:08:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                     // 等 240 → 00:12,封顶到下一个点 00:10
        #expect(rig.timer.armedAt == date("2026-12-14T00:10:00Z"))
        rig.now = date("2026-12-14T00:10:00Z")
        _ = await TestWaits.finished(rig.source.refresh())                     // 新的点 00:10,从 60 秒起
        #expect(rig.timer.armedAt == date("2026-12-14T00:11:00Z"))
        _ = await TestWaits.finished(rig.source.update([]))
        #expect(rig.timer.armedAt == nil)
    }

    @Test("夏令时回拨日:01:30 出现两次,跨过两次只发一次(端到端)")
    func repeatedTimeFiresOnce() async {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        let early = ScheduleTrigger(name: "early", title: nil, instruction: "x", spec: .daily(hour: 1, minute: 30, weekdays: []))
        let rig = Rig(now: date("2026-11-01T04:00:00Z"), calendar: newYork)  // 当地 00:00 EDT
        _ = await TestWaits.finished(rig.source.update([early]))
        #expect(rig.timer.armedAt == date("2026-11-01T05:30:00Z"))
        rig.now = date("2026-11-01T05:30:00Z")              // 第一次 01:30 EDT
        rig.timer.ring()
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.count == 1)
        #expect(rig.timer.armedAt == date("2026-11-02T06:30:00Z"))  // 第二次不拨,直接到次日
        for now in ["2026-11-01T06:30:00Z", "2026-11-01T06:45:00Z", "2026-11-01T09:00:00Z"] {
            rig.now = date(now)
            _ = await TestWaits.finished(rig.source.refresh())
        }
        #expect(rig.delivered.count == 1)
    }

    @Test("状态里「已处理到」比现在晚 6 小时以上(时间被往回拨):当刚第一次见到,不补,之后照常到点")
    func stateAheadOfClock() async {
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        rig.state.markHandled("brief", slot: date("2026-12-20T01:00:00Z"))  // 往回拨之前记的
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.state.entries["brief"]?.firstSeen == date("2026-12-14T00:00:00Z"))
        #expect(rig.state.entries["brief"]?.lastFired == nil)
        rig.now = date("2026-12-14T01:00:00Z")
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.map(\.id) == ["brief@2026-12-14T01:00:00Z"])
        // 晚出不到 6 小时不动
        let near = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(near.source.update([brief]))
        near.state.markHandled("brief", slot: date("2026-12-14T05:00:00Z"))
        _ = await TestWaits.finished(near.source.refresh())
        #expect(near.state.entries["brief"]?.lastFired == date("2026-12-14T05:00:00Z"))
    }

    @Test("交 hub 的当口配置换了:不在当前配置里的项不再交、不记已处理")
    func configChangedMidway() async {
        let inbox = ScheduleTrigger(name: "inbox", title: nil, instruction: "看收件箱", spec: .every(minutes: 30))
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief, inbox]))
        rig.now = date("2026-12-14T01:00:00Z")
        rig.onDeliver = { [unowned rig] _ in
            rig.onDeliver = nil
            rig.source.update([])
        }
        _ = await TestWaits.finished(rig.source.refresh())
        #expect(rig.delivered.count == 1)  // 第一项已交出;第二项不再交
        #expect(rig.state.entries.isEmpty)
    }

    @Test("去掉某项撤掉它的闹钟;时间表改了当新的一项,不补改之前的点")
    func configChanges() async {
        let rig = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar)
        _ = await TestWaits.finished(rig.source.update([brief]))
        #expect(rig.timer.armedAt == date("2026-12-14T01:00:00Z"))
        _ = await TestWaits.finished(rig.source.update([]))
        #expect(rig.timer.armedAt == nil)
        _ = await TestWaits.finished(rig.source.update([brief]))
        // 10:30 把时间改成 10:00:今天 10:00 在改之前,不补
        rig.now = date("2026-12-14T02:30:00Z")
        let moved = ScheduleTrigger(name: "brief", title: "早报", instruction: "整理今天的日程", spec: .daily(hour: 10, minute: 0, weekdays: []))
        _ = await TestWaits.finished(rig.source.update([moved]))
        #expect(rig.delivered.isEmpty)
        #expect(rig.timer.armedAt == date("2026-12-15T02:00:00Z"))
    }

    @Test("状态落盘:重新打开仍记得第一次见到;状态文件 600")
    func statePersists() async throws {
        // 状态文件放进自己的子目录:打开时会枚举它所在的目录清残留,直接放在系统临时目录的根上时,
        // 那里攒了几万个条目(2026-12-18 本机 4.2 万个),一次枚举约 1 秒、占着主线程,整套里排在后面的等待全被拖住
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-schedule-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("schedule.json")
        let first = Rig(now: date("2026-12-14T00:00:00Z"), calendar: calendar, state: ScheduleState(url: url))
        _ = await TestWaits.finished(first.source.update([brief]))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".\(url.lastPathComponent).") }
        #expect(leftovers.isEmpty)  // 临时文件改名后不留
        // 上次写到一半留下的临时文件:打开时清掉
        let directory = url.deletingLastPathComponent()
        let stale = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let foreign = directory.appendingPathComponent(".\(url.lastPathComponent).mine.tmp")  // 不是 write 起的名字
        try Data("x".utf8).write(to: stale)
        try Data("x".utf8).write(to: foreign)
        _ = ScheduleState(url: url)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: foreign.path))
        // 重启:09:30 起来,09:00 晚于第一次见到,补
        let second = Rig(now: date("2026-12-14T01:30:00Z"), calendar: calendar, state: ScheduleState(url: url))
        _ = await TestWaits.finished(second.source.update([brief]))
        #expect(second.delivered.count == 1)
        // 再重启:已处理记在文件里,不再发
        let third = Rig(now: date("2026-12-14T01:40:00Z"), calendar: calendar, state: ScheduleState(url: url))
        _ = await TestWaits.finished(third.source.update([brief]))
        #expect(third.delivered.isEmpty)
    }

    @Test("状态文件的位置上是目录或坏文件:当没有记录(各项从现在起算),不崩")
    func unreadableState() async throws {
        // 多套一层目录:打开时会枚举 url 所在的目录,dir 的上一级不能是系统临时目录的根(理由见 statePersists)
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-schedule-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("state-as-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(ScheduleState(url: dir).entries.isEmpty)
        let garbage = dir.appendingPathComponent("state.json")
        try Data("{ nope".utf8).write(to: garbage)
        #expect(ScheduleState(url: garbage).entries.isEmpty)
    }

    @Test("写失败(改名的目标是个非空目录):报 unwritable,不留临时文件;父目录不在就建成 700")
    func regularFileWrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-rf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("home/state.json")
        try RegularFile.write(Data("{}".utf8), to: nested)
        let dirMode = try FileManager.default.attributesOfItem(atPath: nested.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
        #expect(dirMode?.intValue == 0o700)
        let blocked = root.appendingPathComponent("blocked.json")
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("inside"), withIntermediateDirectories: true)
        #expect(throws: RegularFile.Failure.self) { try RegularFile.write(Data("{}".utf8), to: blocked) }
        do {
            try RegularFile.write(Data("{}".utf8), to: blocked)
        } catch let failure as RegularFile.Failure {
            if case .unwritable = failure {} else { Issue.record("应是 unwritable:\(failure)") }
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test("同一个点交给 hub 两次(状态没来得及记就重启):日志库里只有一条")
    func hubDeduplicates() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let event = ScheduleSource.event(brief, slot: date("2026-12-14T01:00:00Z"), late: false, calendar: calendar)
        #expect(await hub.receive(event, from: TriggerConfig.scheduleEntry) != nil)
        #expect(await hub.receive(event, from: TriggerConfig.scheduleEntry) == nil)
        #expect(try store.events(ofType: "schedule.brief").events.count == 1)
        #expect(try store.events(ofType: "schedule.brief").events.first?.source == "schedule")
    }

    @Test("墙上时间闹钟:拨到已过的时刻(含 1970 年)立即到点;重拨替换、拨 nil 撤掉")
    func wallClockTimer() async {
        let timer = WallClockTimer()
        var rang: [String] = []
        let once = ResumeOnce()
        // 超时(.timeLimit)靠取消:取消时也恢复 continuation 并判失败,不会一直挂着
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                once.set(done)
                timer.arm(at: Date.distantFuture) { rang.append("远处") }
                timer.arm(at: Date(timeIntervalSince1970: 0)) {  // 替换掉上一个
                    rang.append("已过")
                    once.resume()
                }
            }
        } onCancel: {
            once.resume()
        }
        timer.arm(at: nil) {}
        #expect(rang == ["已过"])
    }

    @Test("醒来、时钟改了、时区变了:都叫一次重看")
    func wakeSignals() async {
        var calls = 0
        let signals = ScheduleWakeSignals { calls += 1 }
        defer { signals.stop() }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        #expect(calls == 3)
    }
}
