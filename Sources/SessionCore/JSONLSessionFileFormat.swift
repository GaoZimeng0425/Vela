import Foundation

// JSONL 落盘格式:对应 DSH session-persistence-jsonl/src/format.ts 的 compression: 'none' 那条路。
// 文件是 `<root>/<id>.jsonl`(ADR-0033 5.4:一场会话一个文件):首行是 `type: 'session'` 的会话头,
// 之后每事件一行、以换行结束。键名照 format.ts:84-99;可选字段缺省不写键、绝不写 null,
// `delegationDepth` 恒写(DSH 的必填键,缺省 0);Vela 的自有头字段 `vela` 并列附加(ADR-0033 5.2)。
// 压缩(zstd 帧)、世代文件名(vN)、迁移链与 projectDir/sessionDir 的目录层级都不搬:
// Vela 第一版格式只有一个版本,会话 id 直接当文件名(不安全当场拒,见后端)。
// 撕裂尾的规矩:最后一行没有换行,或从第一个解不开的行起,都算撕裂尾——不进读结果,
// committedBytes 停在最后一个完整好行之后,也就是安全追加点(format.ts:388-540 的扫描器,
// recovery: 'recoverable' 的行为)。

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
    /// 未来的格式连形状都不保证满足,用户必须看到「升级 harness」,绝不能是「损坏」。
    /// 形状不合格抛损坏(detail 由调用方包上下文);版本不受支持抛 formatUnsupported(不带路径,
    /// 由调用方补)。DSH 的 assertNoRetiredHeaderFields 不搬:Vela 第一版格式没有退役字段
    /// (format.ts:106-111)。
    static func decodeHeaderLine(_ value: JSONValue) throws -> SessionHeader {
        if case .number(let rawVersion)? = value["version"],
           Int(exactly: rawVersion.rounded()) != SESSION_FORMAT_VERSION {
            let idText = value["id"]?.stringValue ?? "?"
            throw SessionPersistenceError.formatUnsupported(
                message: sessionFormatVersionRefusal(idText, Int(rawVersion.rounded())), location: nil)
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

    /// JSON 数字 → 非负整数(isHeaderLine 的 safe-integer 检查,含拒绝 -0)。
    private static func nonNegativeInt(_ value: JSONValue?) -> Int? {
        guard case .number(let n) = value,
              n == n.rounded(), n >= 0, n <= Double(Int.max),
              !(n == 0 && n.sign == .minus) else { return nil }
        return Int(n)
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

    /// 解析完整或撕裂的 JSONL 缓冲成保留的事件前缀(format.ts:534-540 的 scanLog)。逐行解码:
    /// 未知又没标 `ignorable` 的类型当场结构性拒绝(format.ts:493-499 的规矩,先于可恢复尾巴);
    /// 其余行级失败(JSON 解不开、载荷校验不过)记成撕裂尾的起点,停止扫描——之后的字节
    /// 一律不信任,也不进读结果。头行本身解不开是损坏,不是撕裂尾。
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
        while scanOffset < buffer.count {
            guard let newline = buffer[scanOffset...].firstIndex(of: 0x0A) else { break }
            let line = buffer[scanOffset..<newline]
            do {
                events.append(try decodeEventLine(line, expectedId: expectedId, location: location, decoder: decoder))
            } catch let error as SessionPersistenceError {
                if case .formatUnsupported = error { throw error }
                break
            }
            scanOffset = buffer.index(after: newline)
            committedBytes = scanOffset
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

    /// 解一行事件:JSON 解析 → 词表门 → 信封与载荷解码。词表门的消息与
    /// validateStoredEvents(storage-contract.ts:69-104)逐字一致。
    private static func decodeEventLine(_ line: Data,
                                        expectedId: SessionId,
                                        location: SessionLocation,
                                        decoder: JSONDecoder) throws -> SessionEvent {
        let value: JSONValue
        do {
            value = try decoder.decode(JSONValue.self, from: Data(line))
        } catch {
            throw SessionPersistenceError.corruption("unparsable committed event line is not valid JSON")
        }
        let type = value["type"]?.stringValue
        let ignorable = value["ignorable"] == .bool(true)
        if type == nil || (!SessionEventData.knownEventTypes.contains(type!) && !ignorable) {
            let reason = "session \"\(expectedId)\" contains event type \"\(type ?? "(none)")\" unknown to this harness and not marked ignorable; refusing to interpret the log — it was likely written by a newer harness"
            throw SessionPersistenceError.formatUnsupported(
                message: formatRefusal(reason, location), location: location)
        }
        do {
            return try decoder.decode(SessionEvent.self, from: Data(line))
        } catch {
            throw SessionPersistenceError.corruption(
                "committed event failed validation: \(String(describing: error))")
        }
    }
}
