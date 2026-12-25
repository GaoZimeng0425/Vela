import Foundation

/// 备料中的一句话:临时那一行的行号,和换了对话后重新挂上所需的内容
struct PreparingInput {
    var row: Int
    let text: String
    let source: ChatFeed.Source
    let attachments: [InputAttachment]
    /// 备料期间按了停止:那一行已改标「未处理」、不再占 Esc,备完也不收
    var stopped = false
}

/// 收下之前:要先花时间(转图)的话还没进收件口,停止清不到它,换对话带不走它,都在这里管
extension MainAgentRunner {
    /// 先上屏标「待处理」、占住 Esc
    public func beginPreparing(id: String, text: String, source: ChatFeed.Source, attachments: [InputAttachment]) {
        let row = feed?.addPreparingInput(text: text, source: source, attachments: attachments, mark: .pending) ?? 0
        preparing[id] = PreparingInput(row: row, text: text, source: source, attachments: attachments)
        refreshAnsweringPerson()
    }

    /// 备料完了(收下了或放弃了):临时那一行拿掉;停止过的那一行就是最后的「未处理」,留着
    public func endPreparing(_ id: String) {
        guard let entry = preparing.removeValue(forKey: id) else { return }
        if !entry.stopped { feed?.removeLocalRow(entry.row) }
        refreshAnsweringPerson()
    }

    /// 这个时刻发出的话是不是已经被后来的停止盖掉了
    public func isStopped(recordedAt: TimeInterval) -> Bool {
        stoppedAt.map { recordedAt <= $0 } ?? false
    }

    /// 停止之前发出、没来得及进收件口的:不收,列表里留一行「未处理」由用户重说
    public func drop(_ input: MainAgentInput, recordedAt: TimeInterval) {
        _ = remember(input.id)
        if preparing[input.id]?.stopped != true { showUnprocessed(input, recordedAt: recordedAt) }
    }

    /// 手动停止时调
    func stopPreparing() {
        stopCount += 1
        stoppedAt = Date().timeIntervalSince1970
        for (id, entry) in preparing where !entry.stopped {
            feed?.markLocalRow(entry.row, .unprocessed)
            preparing[id]?.stopped = true
        }
        refreshAnsweringPerson()
    }

    /// 换了对话、列表清空重来之后,备料中的那几句重新挂上(按发出先后)
    func restorePreparingRows() {
        for (id, entry) in preparing.sorted(by: { (Self.seq(of: $0.key) ?? 0) < (Self.seq(of: $1.key) ?? 0) }) {
            preparing[id]?.row = feed?.addPreparingInput(text: entry.text, source: entry.source, attachments: entry.attachments,
                                                         mark: entry.stopped ? .unprocessed : .pending) ?? 0
        }
    }
}
