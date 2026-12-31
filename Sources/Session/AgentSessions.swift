import AgentCore
import Foundation
import os
import SessionCore
import Transcriber

// 全应用的会话核心(ADR-0033 第 11.2 节):启动时一次建好,次序固定——JSONL 持久化 → 会话登记处 → 投影登记处
// (必须在接线之前:它的热驱动先折投影,事件才进写缓冲)→ 持久化接线 → 投影缓存(在两者之后:处置通知按登记顺序调,
// 缓存的收尾检查点要在格还活着时跑)。主 Agent 的对话、干活任务、听写三种会话都从这里建;循环要的检查点策略也由它给。
// 五个投影(inbox、chat、turnBoundary、task-steps、usage)只在这里登记一次,各处拿同一副手柄。
//
// 不落盘的(`init()`)只有登记处与投影:测试用。落盘的根目录就是 `~/.vela/sessions`。

/// 会话核心的一套:持久化、登记处、投影与检查点策略
public final class AgentSessions: Sendable {
    /// 主 Agent 的对话在会话头里的分类
    public static let dialogueKind = "agent"
    /// 干活任务的一次运行
    public static let taskKind = "task"
    /// 听写
    public static let dictationKind = "dictation"

    /// 保留 30 天(按文件的修改时间算);原始录音只留 7 天
    public static let retentionDays = 30
    public static let audioRetentionDays = 7

    public let store: SessionStore
    public let registry: SessionProjectionRegistry
    /// 循环的检查点策略(发给模型前、顶层工具执行前、下一次请求边界各排空一次)
    public let checkpointPolicy: SessionCheckpointPolicy
    /// 收件口投影的手柄:建收件口命令外壳、读两格的队列都用它
    public let inboxHandle: SessionProjectionHandle<InboxProjection>
    /// 消息列表投影的手柄
    public let chatHandle: SessionProjectionHandle<ChatProjection>
    /// 落盘的那一套;不落盘的为 nil
    public let persistence: (any SessionPersistence)?
    private let binding: SessionPersistenceBinding?
    /// 投影缓存;不落盘的为 nil
    public let cache: SessionProjectionCache?
    private let root: URL?
    private let warnings: @Sendable (String) -> Void
    private let textRedactor: (@Sendable (String) -> String)?
    /// 这个进程接回来时最后一轮没有收尾、补上了收尾的会话
    private let cutShort = OSAllocatedUnfairLock<Set<SessionId>>(initialState: [])

    /// 落到盘上。`root` 是会话目录(新格式与 `pre-0033/` 下的旧文件同在)。首次启动的旧记录转换(`SessionUpgrade.run`)
    /// 与它并行起跑:建这一套只列目录、不动文件,接回对话与清理都排在转换之后。`warnings` 是装载告警、后台写失败的去处,必须给。
    /// `textRedactor` 是落盘抹密钥的抹除器(ADR-0033 第 12 节),JSONL 与投影缓存同一份;nil 原样
    public convenience init(root: URL, warnings: @escaping @Sendable (String) -> Void,
                            textRedactor: (@Sendable (String) -> String)? = nil) throws {
        var options = JSONLSessionPersistenceOptions()
        options.warningHandler = warnings
        options.textRedactor = textRedactor
        // 写得慢只进调试日志(ADR-0024 4.7 第 8 条的「计时」):开 `VELA_DEBUG_EVENTS=1` 才看得到
        options.writeTiming.report = { DebugLog.write($0) }
        let persistence = try JSONLSessionPersistence(root: root, options: options)
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        // 热驱动出错:事件已提交,只报告(多半在日志的锁内,不得阻塞、不得再追加)
        registry.setDriveErrorHandler { session, _, error in
            warnings("会话 \(session.id) 的投影折不动:\(error)")
        }
        let binding = SessionPersistenceBinding(store: store, persistence: persistence,
                                                onBackgroundFailure: { id, error in warnings("会话 \(id) 后台写盘失败:\(error)") })
        let cache = try SessionProjectionCache(registry: registry, store: store, root: root, warningHandler: warnings,
                                               textRedactor: textRedactor)
        self.init(store: store, registry: registry, checkpointPolicy: SessionCheckpointPolicy(store: store), binding: binding,
                  persistence: persistence, cache: cache, root: root, warnings: warnings, textRedactor: textRedactor)
    }

    /// 不落盘:只有登记处与投影
    public convenience init() {
        let store = SessionStore()
        self.init(store: store, registry: SessionProjectionRegistry(store: store),
                  checkpointPolicy: SessionCheckpointPolicy(store: store), binding: nil, persistence: nil, cache: nil, root: nil,
                  warnings: { _ in })
    }

    private init(store: SessionStore, registry: SessionProjectionRegistry, checkpointPolicy: SessionCheckpointPolicy,
                 binding: SessionPersistenceBinding?, persistence: (any SessionPersistence)?, cache: SessionProjectionCache?, root: URL?,
                 warnings: @escaping @Sendable (String) -> Void, textRedactor: (@Sendable (String) -> String)? = nil) {
        self.store = store
        self.registry = registry
        self.checkpointPolicy = checkpointPolicy
        self.binding = binding
        self.persistence = persistence
        self.cache = cache
        self.root = root
        self.warnings = warnings
        self.textRedactor = textRedactor
        do {
            inboxHandle = try registry.register(InboxProjection())
            chatHandle = try registry.register(ChatProjection(redact: textRedactor ?? { $0 }))
            _ = try registry.register(TurnBoundaryProjection())
            _ = try registry.register(TaskStepsProjection())
            _ = try registry.register(UsageProjection())
        } catch {
            fatalError("session projections could not be registered: \(error)") // stateVersion 是常量,登记只可能因程序错误失败
        }
    }

    /// 抹掉密钥,与落盘同一份抹除器(没给的原样):内存里的日志是原文,要拿出去给人看、发事件的先过这里
    @Sendable public func redacted(_ text: String) -> String { textRedactor?(text) ?? text }

    /// 会话 id:UTC「yyyyMMdd-HHmmss」+「-」+ 6 位小写十六进制。按文件名排序即时间序(夏令时回拨、改时区都不乱序)
    public static func makeID(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(formatter.string(from: date))-\(String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)))"
    }

    /// 会话 id 的写法核对。读文件前先核对,外来的 id 拼不出别的路径。按 UTF-8 字节核对:按字符比会让
    /// 「数字 + 组合附加符」这类字符落进 "0"..."9" 的区间
    public static func isWellFormedID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 22, bytes[8] == UInt8(ascii: "-"), bytes[15] == UInt8(ascii: "-") else { return false }
        let digit = { (byte: UInt8) in (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
        let lowerHex = { (byte: UInt8) in digit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) }
        return bytes[0..<8].allSatisfy(digit) && bytes[9..<15].allSatisfy(digit) && bytes[16..<22].allSatisfy(lowerHex)
    }

    // MARK: - 建会话

    /// 新建一场会话。分类进会话头的 `vela`
    public func create(kind: String, model: String? = nil, frontApp: String? = nil, taskRun: TaskRunHeader? = nil) throws -> SessionLog {
        try store.create(Self.makeID(), meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: kind, model: model, frontApp: frontApp, taskRun: taskRun)))
    }

    /// 从一场对话到某一步为止的记录造一场新的对话(ADR-0059 第四批「从这里另开一条对话」):会话核心的分叉,
    /// 补上这边的身份——也是一场对话、用同一个模型、记着从哪一场分出来(新的一场不替掉原来那场)
    public func fork(_ source: SessionLog, boundary: SessionSeq) throws -> SessionLog {
        try store.fork(.log(source), boundary: boundary,
                       vela: VelaSessionHeader(kind: Self.dialogueKind, model: source.header.vela?.model),
                       parent: source.id)
    }

    /// 接回盘上已有的一场会话(启动恢复、切回旧对话都走这里):崩溃留下的收尾先补上,再把缓存里的投影装进格。
    /// 已经活着的那场原样交回
    public func open(_ id: SessionId) async throws -> SessionLog {
        if let live = store.get(id) { return live }
        guard let binding else { throw SessionError.storeGate("session \"\(id)\" is not stored") }
        let session = try await binding.attach(id, repair: { [cutShort] persisted in
            let closers = interruptedTurnClosers(persisted)
            if !closers.isEmpty { cutShort.withLock { _ = $0.insert(id) } }
            return closers
        })
        if let cache {
            do {
                _ = try cache.hydratePrepared(session, events: session.snapshotEvents())
            } catch {
                // 装不进格就当没接回来:活会话撤回(等写盘的句柄关掉,下一次才接得回来),错误照旧抛给调用方——
                // 留着一场折不出投影的活会话,下一次 open 会把它原样交出去
                store.remove(session.id)
                await binding.waitUntilClosed(session.id)
                throw error
            }
        }
        return session
    }

    /// 这场会话是这个进程接回来的,上次退出时最后一轮没做完(补过收尾的只认第一次,下次启动不再算)
    public func wasCutShort(_ id: SessionId) -> Bool { cutShort.withLock { $0.contains(id) } }

    /// 一场会话不再用:先把日志排空,从登记处拿掉,等写盘的句柄关掉——文件的写所有权随句柄放开,
    /// 下一个来接的(切回旧对话、重启后的新进程)马上接得回来,不会撞上「已有持有者」。文件留着
    public func retire(_ session: SessionLog) async {
        do {
            try await store.flush(session)
        } catch {
            DebugLog.write("放下会话 \(session.id) 之前没排空:\(error)")
        }
        store.remove(session.id)
        await binding?.waitUntilClosed(session.id)
    }

    /// 一场建出来又不要了的会话(「从这里另开一条对话」没成,ADR-0059 第四批):从登记处拿掉、等写盘的句柄关掉,
    /// 把它的文件、锁、投影缓存一并删掉。建出来那一刻种子就落了盘,只拿掉登记的话文件还在——`/resume` 的清单会多出
    /// 一场没人开过的,重启还可能接回它。只对没人接过的会话用;聊过的那场要留着走 `retire`
    public func discard(_ session: SessionLog) async {
        store.remove(session.id)
        await binding?.waitUntilClosed(session.id)
        guard let root else { return }
        for name in ["\(session.id).jsonl", "\(session.id).jsonl.lock", "session_projcache/sessions/\(session.id).json"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// 一场会话的全部事件:活着的直接读,其余的冷读文件。`ownOnly`:分出来的那场不要带过来的旧事件
    public func events(of id: SessionId, ownOnly: Bool = false) async throws -> [SessionEvent] {
        if let live = store.get(id) { return ownOnly ? live.ownEvents() : live.snapshotEvents() }
        guard let persistence else { throw SessionError.storeGate("session \"\(id)\" is not stored") }
        // 冷读之前核对写法:id 直接拼进文件路径,外来的 id 不能拼出别的路径
        guard Self.isWellFormedID(id) else { throw SessionError.invalidPayload("session id \"\(id)\" is not a session id") }
        let handle = try await persistence.open(id, access: .read)
        defer { Task { _ = try? await handle.close() } }
        return try await handle.read(offset: ownOnly ? handle.inheritedEventCount.value : nil, length: nil)
    }

    /// 盘上某一种用途的会话,最近改动过的在前
    public func stored(kind: String) async -> [SessionPersistenceSnapshot] {
        await listed().filter { $0.header.vela?.kind == kind }
            .sorted { Self.lastActivity($0) > Self.lastActivity($1) }
    }

    /// 盘上的会话。列不出来(磁盘出事)报一条警告、当作没有:不悄悄吞成「一场都没有」
    func listed() async -> [SessionPersistenceSnapshot] {
        guard let persistence else { return [] }
        do {
            return try await persistence.list()
        } catch {
            warnings("会话目录列不出来:\(error)")
            return []
        }
    }

    /// 一场会话最后一次写入的时刻:文件的修改时间;读不到(或已经不在盘上)退回头的创建时刻
    public static func lastActivity(_ snapshot: SessionPersistenceSnapshot) -> Date {
        if let path = snapshot.location?.path,
           let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let modified = attributes[.modificationDate] as? Date {
            return modified
        }
        return Date(timeIntervalSince1970: Double(snapshot.header.createdAt) / 1000)
    }

    /// 一场对话的摘要(切回列表用):第一句用户原话、用户的话与回复一共几条、最后一次写入的时刻。
    /// 行取投影缓存里的消息列表(零盘读);缓存里没有(或版本对不上)把事件读回来现折
    public func dialogueSummary(_ snapshot: SessionPersistenceSnapshot) async -> ResumableConversation? {
        guard let view = await chatView(snapshot) else { return nil }
        var firstSaid: String?
        var count = 0
        for row in view.rows {
            switch row.kind {
            case .user(let text, _):
                // 只附了文件没打字的:标题写附了什么
                if firstSaid == nil { firstSaid = text.isEmpty ? Self.attachmentTitle(row.attachments) : text }
                count += 1
            case .assistant, .eventLabel: count += 1
            case .tool, .task, .notice: break
            }
        }
        return ResumableConversation(id: snapshot.header.id, lastAt: Self.lastActivity(snapshot), firstSaid: firstSaid, messageCount: count)
    }

    private static func attachmentTitle(_ attachments: [ChatAttachment]?) -> String {
        guard let attachments, !attachments.isEmpty else { return "" }
        return "附件:" + attachments.map(\.file.name).joined(separator: "、")
    }

    /// 启动时接回的那一场:最近改动过、有内容的一场主 Agent 对话;一场都没有为 nil。
    /// 有内容 = 消息列表上有行,或收件口里还有没读的输入。只记了一句话的录音(`vela/utterance`,会话头的分类也是主 Agent)、
    /// 开了一场还没说上话就退出的,都没有可接的内容
    public func latestDialogue() async -> SessionLog? {
        for snapshot in await stored(kind: Self.dialogueKind) {
            guard await hasContent(snapshot) else { continue }
            do {
                return try await open(snapshot.header.id)
            } catch {
                // 不悄悄换成上一场:接不回来就报出来,用户还能从切回列表里找
                warnings("最近一场对话 \(snapshot.header.id) 接不回来:\(error)")
                return nil
            }
        }
        return nil
    }

    private func hasContent(_ snapshot: SessionPersistenceSnapshot) async -> Bool {
        if cachedChatView(snapshot)?.rows.isEmpty == false { return true }
        guard let events = await coldRead(snapshot) else { return false }
        return Self.chatView(folding: events)?.rows.isEmpty == false || Self.hasUnreadInbox(events)
    }

    /// 冷读一场会话的事件;读不出来报一条警告
    private func coldRead(_ snapshot: SessionPersistenceSnapshot) async -> [SessionEvent]? {
        do {
            return try await events(of: snapshot.header.id)
        } catch {
            warnings("会话 \(snapshot.header.id) 的事件读不出来:\(error)")
            return nil
        }
    }

    /// 这场对话的消息列表:先取投影缓存(零盘读),缓存里没有(或版本对不上)把事件读回来现折
    private func chatView(_ snapshot: SessionPersistenceSnapshot) async -> ChatView? {
        if let cached = cachedChatView(snapshot) { return cached }
        guard let events = await coldRead(snapshot) else { return nil }
        return Self.chatView(folding: events)
    }

    private func cachedChatView(_ snapshot: SessionPersistenceSnapshot) -> ChatView? {
        let keys: Set<String> = [ChatProjection.key]
        guard let cached = cache?.cachedSnapshot(snapshot.header, keys: keys), let value = cached.values[ChatProjection.key] else { return nil }
        return try? JSONDecoder().decode(ChatView.self, from: Data(value.encoded().utf8))
    }

    /// 事件从头折出消息列表;折不动(坏事件)为 nil
    static func chatView(folding events: [SessionEvent]) -> ChatView? {
        var state = ChatState()
        let projection = ChatProjection()
        for event in events {
            guard let next = try? projection.apply(state, event: event) else { return nil }
            state = next
        }
        return projection.view(state)
    }

    /// 事件折到最后,收件口的两格里还有没有没读的输入
    static func hasUnreadInbox(_ events: [SessionEvent]) -> Bool {
        var state = InboxProjectionState()
        let projection = InboxProjection()
        for event in events {
            state = (try? projection.apply(state, event: event)) ?? state
        }
        let queues = projection.view(state)
        return !queues.nextTurn.isEmpty || !queues.nextStep.isEmpty
    }

    /// 记录目录(不落盘的为 nil)
    public var directory: URL? { root }

    // MARK: - 附件

    /// 一场会话的附件目录 `<root>/<会话 id>/`(外存的截图、录音):目录 0700,本机其他账户不可读;日志里只留文件名。
    /// 不落盘的为 nil
    public func attachments(of sessionID: String) -> URL? {
        guard let root, Self.isWellFormedID(sessionID) else { return nil }
        let url = root.appendingPathComponent(sessionID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        } catch {
            DebugLog.write("会话附件目录建不出来 \(url.path):\(error)")
            return nil
        }
    }

    /// 截图字节不进日志:工具结果里的图存在这场会话的附件目录里,名字 `tool-<序号>.jpg`(ADR-0033 第 11.3 节)。
    /// 不落盘的只留名字、取不回(请求里就不带图)
    public var images: any SessionImageStoring { FileSessionImages(sessions: self) }

    /// 会话附件目录里一张图的位置(消息列表的缩略图用);不落盘、名字或会话 id 不对时为 nil
    public func imageURL(name: String, session: String) -> URL? {
        guard let root, Self.isWellFormedID(session), !name.contains("/") else { return nil }
        return root.appendingPathComponent(session, isDirectory: true).appendingPathComponent(name)
    }

    /// 听写的原始录音存成这场会话附件目录里的 `utterance-<序号>.wav`;不落盘、没有采样、写不进去时为 nil
    public func saveAudio(_ audio: RecordedAudio, session: SessionLog) -> String? {
        guard root != nil, !audio.samples.isEmpty, let directory = attachments(of: session.id) else { return nil }
        let name = "utterance-\(session.seq.value).wav"
        do {
            try Self.wav(audio).write(to: directory.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            DebugLog.write("会话附件 \(session.id)/\(name) 写入失败: \(error.localizedDescription)")
            return nil
        }
    }

    /// 单声道 16-bit PCM WAV(录音存档;Float 截到 ±1,NaN 记为静音)
    static func wav(_ audio: RecordedAudio) -> Data {
        let rate = UInt32(audio.sampleRate.rounded())
        let dataBytes = UInt32(audio.samples.count * 2)
        var data = Data(capacity: 44 + Int(dataBytes))
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(dataBytes)
        // 一次转换、一次追加(长录音也不逐采样追加)
        let pcm = audio.samples.map { $0.isNaN ? 0 : Int16((max(-1, min(1, $0)) * Float(Int16.max)).rounded()).littleEndian }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

/// 工具结果里的图落在会话的附件目录里
private struct FileSessionImages: SessionImageStoring {
    let sessions: AgentSessions

    func put(_ jpeg: Data, session: SessionId, seq: Int) throws -> String {
        let name = "tool-\(seq).jpg"
        guard let directory = sessions.attachments(of: session) else { return name }
        try jpeg.write(to: directory.appendingPathComponent(name), options: .atomic)
        return name
    }

    func put(_ jpeg: Data, session: SessionId, name: String) throws {
        guard !name.contains("/"), let directory = sessions.attachments(of: session) else { throw SessionImagesUnavailable() }
        try jpeg.write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func get(_ name: String, session: SessionId) -> Data? {
        sessions.imageURL(name: name, session: session).flatMap { try? Data(contentsOf: $0) }
    }
}
