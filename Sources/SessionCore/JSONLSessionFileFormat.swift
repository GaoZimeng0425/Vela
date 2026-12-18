import Foundation

// JSONL 落盘格式:对应 DSH session-persistence-jsonl/src/format.ts 的 compression: 'none' 那条路。
// 文件是 `<root>/<id>.jsonl`(ADR-0033 5.4:一场会话一个文件):首行是 `type: 'session'` 的会话头,
// 之后每事件一行、以换行结束。键名照 format.ts:84-99;可选字段缺省不写键、绝不写 null,
// `delegationDepth` 恒写(DSH 的必填键,缺省 0);Vela 的自有头字段 `vela` 并列附加(ADR-0033 5.2)。
// 压缩(zstd 帧)、世代文件名(vN)、迁移链与 projectDir/sessionDir 的目录层级都不搬:
// Vela 第一版格式只有一个版本,会话 id 直接当文件名(不安全当场拒,见后端)。
// 撕裂尾的规矩(recovery: 'recoverable',format.ts:480-540):最后一行没有换行是撕裂尾;
// 完整行解不开时,首个问题记下、继续扫,后面的行只在出现 `turn/end` 哨兵时把问题当场抛出
// (硬失败),否则前缀照常返回、从坏行起的字节由写路径截掉——细节见 scanLog。

/// 一份已解码的存储日志:头、从最后一个继承标记推出的精确前缀长度、合法连续事件前缀、安全追加点。
struct StoredLogScan {
    let header: SessionHeader
    let inheritedEventCount: SessionLogOffset
    let events: [SessionEvent]
    /// 最后一个完整好行之后的字节偏移;安全追加点。
    let committedBytes: Int
}

enum SessionFileFormat {
    // MARK: - 会话头行

    /// 编出文件首行(format.ts:120-135 的 toHeaderLine)。`inheritedEventCount` 只用于快败校验,
    /// 不进头行:精确继承切点活在最后一个带标记的 `session/end-seed` 事件上(format.ts:81-83),
    /// 读回时从事件里推。
    static func encodeHeaderLine(_ header: SessionHeader, inheritedEventCount: SessionLogOffset?) throws -> String {
        if header.isSeeded && inheritedEventCount == nil {
            throw SessionPersistenceError.corruption("seeded session header requires an inherited event count")
        }
        let cut = try SessionLogOffset(inheritedEventCount?.value ?? 0)
        if !header.isSeeded && cut.value != 0 {
            throw SessionPersistenceError.corruption("unseeded session header inherited event count must be 0")
        }
        struct Line: Encodable {
            let type: String
            let version: Int
            let id: SessionId
            let createdAt: Int64
            let cwd: String?
            let parentSession: SessionId?
            let isSeeded: Bool
            let origin: SessionOrigin?
            let delegationDepth: Int
            let agentPreset: String?
            let vela: VelaSessionHeader?
        }
        let line = Line(type: "session",
                        version: header.version,
                        id: header.id,
                        createdAt: header.createdAt,
                        cwd: header.cwd,
                        parentSession: header.parentSession,
                        isSeeded: header.isSeeded,
                        origin: header.origin,
                        delegationDepth: header.delegationDepth ?? 0,
                        agentPreset: header.agentPreset,
                        vela: header.vela)
        let data = try JSONEncoder().encode(line)
        return String(decoding: data, as: UTF8.self)
    }

    /// 解析首行的 JSON 值成会话头。版本门先于形状校验(format.ts:336-348 的 refuseForeignFormatVersion):
    /// 未来的格式连形状都不保证满足,用户必须看到「升级 harness」,绝不能是「损坏」。比较照 DSH
    /// 是「不等于」而不是「取整后不等于」——`1.5`、`1e300` 都要被拒;拒绝文本拿原始数字直接进
    /// 模板,不做可能 trap 的整数转换。
    /// 形状不合格抛损坏(detail 由调用方包上下文);版本不受支持抛 formatUnsupported(不带路径,
    /// 由调用方补)。DSH 的 assertNoRetiredHeaderFields 不搬:Vela 第一版格式没有退役字段
    /// (format.ts:106-111)。
    static func decodeHeaderLine(_ value: JSONValue) throws -> SessionHeader {
        if case .number(let rawVersion)? = value["version"],
           rawVersion != Double(SESSION_FORMAT_VERSION) {
            let idText = value["id"]?.stringValue ?? "?"
            throw SessionPersistenceError.formatUnsupported(
                message: sessionFormatVersionRefusal(idText, rawVersion), location: nil)
        }
        let notHeader = SessionPersistenceError.corruption("first line is not a session header")
        // isHeaderLine(format.ts:160-188):必填键齐全、键集合封闭、逐个值域查。
        let allowedKeys: Set<String> = [
            "type", "version", "id", "createdAt", "isSeeded", "delegationDepth",
            "cwd", "parentSession", "origin", "agentPreset", "vela",
        ]
        guard case .object(let fields) = value,
              Set(fields.keys).isSubset(of: allowedKeys),
              fields["type"]?.stringValue == "session",
              nonNegativeInt(fields["version"]) != nil,
              let id = fields["id"]?.stringValue,
              let createdAt = nonNegativeInt(fields["createdAt"]),
              let isSeeded = boolValue(fields["isSeeded"]),
              let delegationDepth = nonNegativeInt(fields["delegationDepth"]) else {
            throw notHeader
        }
        var cwd: String?
        if let raw = fields["cwd"] {
            guard case .string(let text) = raw, text.hasPrefix("/") else { throw notHeader }
            cwd = text
        }
        var parentSession: SessionId?
        if let raw = fields["parentSession"] {
            guard case .string(let text) = raw else { throw notHeader }
            parentSession = text
        }
        var origin: SessionOrigin?
        if let raw = fields["origin"] {
            guard case .string(let text) = raw, let parsed = SessionOrigin(rawValue: text) else { throw notHeader }
            origin = parsed
        }
        var agentPreset: String?
        if let raw = fields["agentPreset"] {
            guard case .string(let text) = raw else { throw notHeader }
            agentPreset = text
        }
        var vela: VelaSessionHeader?
        if let raw = fields["vela"] {
            guard let data = try? JSONEncoder().encode(raw),
                  let decoded = try? JSONDecoder().decode(VelaSessionHeader.self, from: data) else {
                throw notHeader
            }
            vela = decoded
        }
        // delegationDepth 缺省 0 编进行里;读回时 0 还原成缺省——与「顶层即零」的语义一致,
        // 往返不留 nil 与 0 的差别。
        return SessionHeader(version: SESSION_FORMAT_VERSION,
                             id: id,
                             createdAt: Int64(createdAt),
                             cwd: cwd,
                             parentSession: parentSession,
                             isSeeded: isSeeded,
                             origin: origin,
                             delegationDepth: delegationDepth == 0 ? nil : delegationDepth,
                             agentPreset: agentPreset,
                             vela: vela)
    }

    /// JSON 数字 → 非负整数(isHeaderLine 的 safe-integer 检查,含拒绝 -0)。用 `Int(exactly:)`
    /// 收:放不进 Int 的数字(比如 2^63)得到 nil、走形状拒绝,而不是 `Int(n)` 当场 trap——
    /// 这条在读文件的路径上,落盘的字节不能有让进程崩掉的力量。
    private static func nonNegativeInt(_ value: JSONValue?) -> Int? {
        guard case .number(let n) = value,
              let parsed = Int(exactly: n), parsed >= 0,
              !(n == 0 && n.sign == .minus) else { return nil }
        return parsed
    }

    private static func boolValue(_ value: JSONValue?) -> Bool? {
        guard case .bool(let b) = value else { return nil }
        return b
    }

    // MARK: - 事件行

    /// 一批事件序列化成 JSONL 行,行间以换行连接、末尾带换行(format.ts:309-317 的 eventLines
    /// 加写入方补的终换行)。空批次编成空数据。
    static func encodeEventBatch(_ events: [SessionEvent]) throws -> Data {
        let encoder = JSONEncoder()
        var data = Data()
        for (index, event) in events.enumerated() {
            if index > 0 { data.append(0x0A) }
            data += try encoder.encode(event)
        }
        if !events.isEmpty { data.append(0x0A) }
        return data
    }

    // MARK: - 扫描

    /// 解析完整或撕裂的 JSONL 缓冲成保留的事件前缀(format.ts:534-540 的 scanLog),行级规矩
    /// 照 consumeEventLine 的 recovery: 'recoverable'(format.ts:480-523)逐行移植:
    /// - 完整行 JSON 解不开:首个问题记下(issue,文本照 DSH 带「unparsable committed event at
    ///   line N」),这行不计入前缀,继续扫后面的完整行;
    /// - 词表门(不认识又没标 `ignorable`)照旧当场抛,先于可恢复尾巴(format.ts:493-499);
    /// - 已有问题时,后面的完整行只当哨兵看:是 `turn/end` 就把记下的问题当场抛出(硬失败,
    ///   一个字节不动),别的跳过;
    /// - 行解得开 JSON 但过不了信封/载荷解码:记成新的问题(文本照 DSH 的「invalid committed
    ///   event at line N: detail」);这行本身是 `turn/end` 就当场抛,否则继续扫;
    /// - 成功的行才推进 committedBytes;最后一行没有换行仍按撕裂尾忽略。
    /// 扫到文件尾都没有 `turn/end` 哨兵时,问题不抛——前缀照常返回,尾巴由写路径在第一次
    /// 新追加之前截掉。头行本身解不开是损坏,不是撕裂尾。
    static func scanLog(_ buffer: Data, expectedId: SessionId, location: SessionLocation) throws -> StoredLogScan {
        guard let headerNewline = buffer.firstIndex(of: 0x0A) else {
            throw SessionPersistenceError.corruption("empty or header-less session log")
        }
        let headerText = String(decoding: buffer[..<headerNewline], as: UTF8.self)
        guard let headerValue = JSONValue.parse(headerText) else {
            throw SessionPersistenceError.corruption("header line is not valid JSON")
        }
        let header = try decodeHeaderLine(headerValue)
        let decoder = JSONDecoder()
        var events: [SessionEvent] = []
        var committedBytes = buffer.index(after: headerNewline)
        var scanOffset = committedBytes
        var eventLine = 0
        // 首个记下的问题;记下之后,后面的完整行只当 turn/end 哨兵看(format.ts:484-505)。
        var issue: SessionPersistenceError?
        while scanOffset < buffer.count {
            guard let newline = buffer[scanOffset...].firstIndex(of: 0x0A) else { break }
            eventLine += 1
            let line = buffer[scanOffset..<newline]
            let endByte = buffer.index(after: newline)
            // JSON 解不开:记首个问题,继续扫(format.ts:484-490)。
            guard let value = JSONValue.parse(String(decoding: line, as: UTF8.self)) else {
                if issue == nil {
                    issue = SessionPersistenceError.corruption(
                        "corrupt session log: unparsable committed event at line \(eventLine)")
                }
                scanOffset = endByte
                continue
            }
            // 词表门照旧当场抛,先于可恢复尾巴(format.ts:493-499)。
            try refuseUnknownVocabulary(value, expectedId: expectedId, location: location)
            // 已有问题:后面的完整行只当哨兵看(format.ts:501-505)。
            if let recorded = issue {
                if value["type"]?.stringValue == "turn/end" {
                    throw recorded
                }
                scanOffset = endByte
                continue
            }
            // 信封与载荷解码:失败记成新的问题;这行本身是 turn/end 就当场抛(format.ts:506-520)。
            do {
                events.append(try decoder.decode(SessionEvent.self, from: Data(line)))
            } catch {
                let newIssue = SessionPersistenceError.corruption(
                    "corrupt session log: invalid committed event at line \(eventLine): \(String(describing: error))")
                if value["type"]?.stringValue == "turn/end" {
                    throw newIssue
                }
                issue = newIssue
                scanOffset = endByte
                continue
            }
            // 成功的行推进 committedBytes(format.ts:521-522)。
            scanOffset = endByte
            committedBytes = endByte
        }
        // 精确继承切点在最后一个带标记的 `session/end-seed` 上,标记坐在切点位置
        // (validation.ts:429-457 的读法)。seeding 的头必须有它,没有就是损坏。
        let marker = events.last(where: { event in
            if case .sessionEndSeed(let data) = event.data { return data.inherited == true }
            return false
        })
        if header.isSeeded && marker == nil {
            throw SessionPersistenceError.corruption("stored seeded session log has no inherited seed marker")
        }
        return StoredLogScan(
            header: header,
            inheritedEventCount: SessionLogOffset(unvalidated: marker?.seq.value ?? 0),
            events: events,
            committedBytes: committedBytes)
    }

    /// 词表门:目录之外又没标 `ignorable` 的类型拒绝解读。结构性拒绝先于可恢复尾巴
    /// (format.ts:493-499),消息与 validateStoredEvents(storage-contract.ts:69-104)逐字一致。
    private static func refuseUnknownVocabulary(_ value: JSONValue, expectedId: SessionId, location: SessionLocation) throws {
        let type = value["type"]?.stringValue
        let ignorable = value["ignorable"] == .bool(true)
        if type == nil || (!SessionEventData.knownEventTypes.contains(type!) && !ignorable) {
            let reason = "session \"\(expectedId)\" contains event type \"\(type ?? "(none)")\" unknown to this harness and not marked ignorable; refusing to interpret the log — it was likely written by a newer harness"
            throw SessionPersistenceError.formatUnsupported(
                message: formatRefusal(reason, location), location: location)
        }
    }
}
