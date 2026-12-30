import Foundation
import SessionCore

// 写入(按任务口径,与设计报告第 5 节的写法不同):不自拼文件字节(SessionFileFormat 是 SessionCore
// 的内部类型),走真实的持久化后端——
// 1. 规划出事件序列后,先用 SessionLog(id:seed:header:inheritedEventCount:) 做种子构造:
//    这一步是校验闸门,任何一条不合规矩的事件当场抛错(设计报告「默认处理」第 8 条的用意);
// 2. 用 JSONLSessionPersistence(root: 暂存目录) 的 create(header:inheritedEventCount:) 建句柄,
//    append 全部事件,flush,close;
// 3. 读回用 open(_: .read) 的 read()(在核对里做)。
// 这样转出来的文件与以后新写的文件走的是同一条写入路径。

/// 规划事件 → 线上形状的 SessionEvent。信封是七个键的平铺对象、载荷在 "data" 键下
/// (SessionEvent 的编解码形状);这里用强类型的 Encodable 信封逐字段拼,不走 JSON 数字往返。
enum UpgradeWire {
    static func event(from plan: UpgradePlannedEvent, seq: Int) throws -> SessionEvent {
        var ignorable: Bool?
        if case .plugin = plan.data { ignorable = true } // 开放口子的事件一律可忽略(session-store/index.ts:445-454)
        let envelope = Envelope(type: plan.data.type, seq: seq, time: plan.time,
                                ignorable: ignorable, surfaceOp: plan.surfaceOp,
                                sourceEventSeqs: plan.sourceEventSeqs?.map(\.value),
                                payload: plan.data)
        let data = try JSONEncoder().encode(envelope)
        return try JSONDecoder().decode(SessionEvent.self, from: data)
    }

    /// 信封:键名与 SessionEvent.CodingKeys 相同(type/seq/time/ignorable/surfaceOp/sourceEventSeqs/data),
    /// 载荷按词表逐 case 写进 "data"。多建一份自己的 CodingKey 枚举是因为 SessionEvent 的那个是 fileprivate。
    private struct Envelope: Encodable {
        let type: String
        let seq: Int
        let time: Int64
        let ignorable: Bool?
        let surfaceOp: SurfaceOp?
        let sourceEventSeqs: [Int]?
        let payload: SessionEventData

        private enum Keys: String, CodingKey {
            case type, seq, time, ignorable, surfaceOp, sourceEventSeqs, data
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Keys.self)
            try container.encode(type, forKey: .type)
            try container.encode(seq, forKey: .seq)
            try container.encode(time, forKey: .time)
            try container.encodeIfPresent(ignorable, forKey: .ignorable)
            try container.encodeIfPresent(surfaceOp, forKey: .surfaceOp)
            try container.encodeIfPresent(sourceEventSeqs, forKey: .sourceEventSeqs)
            switch payload {
            case .turnStart(let d): try container.encode(d, forKey: .data)
            case .turnEnd(let d): try container.encode(d, forKey: .data)
            case .stepStart(let d): try container.encode(d, forKey: .data)
            case .stepEnd(let d): try container.encode(d, forKey: .data)
            case .userMessage(let d): try container.encode(d, forKey: .data)
            case .developerMessage(let d): try container.encode(d, forKey: .data)
            case .systemMessage(let d): try container.encode(d, forKey: .data)
            case .assistantMessage(let d): try container.encode(d, forKey: .data)
            case .assistantAttempt(let d): try container.encode(d, forKey: .data)
            case .toolCall(let d): try container.encode(d, forKey: .data)
            case .toolResult(let d): try container.encode(d, forKey: .data)
            case .requestHeader(let d): try container.encode(d, forKey: .data)
            case .requestContext(let d): try container.encode(d, forKey: .data)
            case .sessionEndSeed(let d): try container.encode(d, forKey: .data)
            case .agentInboxSpliced(let d): try container.encode(d, forKey: .data)
            case .compactionStart(let d): try container.encode(d, forKey: .data)
            case .compactionSummary(let d): try container.encode(d, forKey: .data)
            case .compactionEnd(let d): try container.encode(d, forKey: .data)
            case .plugin(let d): try container.encode(d.data, forKey: .data)
            }
        }
    }
}

enum SessionUpgradeWriter {
    /// 种子构造:规划事件全部经线上形状转成 SessionEvent,SessionLog 逐条按 append 的同一套校验接纳,
    /// isSeeded=false 自动补尾部普通 session/end-seed(SessionLog.swift:127-129,ADR-0033 4.2
    /// 「continuation → end-seed」的落点:一场转换日志整体是恢复历史)。
    /// 重跑确定性不含这一行:尾部自动补的 session/end-seed 的 time 是转换当下的时刻,
    /// 两次转换只有它不同(其余事件的 time 一律取旧行的 timestamp)。
    static func makeLog(header: SessionHeader, plans: [UpgradePlannedEvent]) throws -> SessionLog {
        var seed: [SessionEvent] = []
        for (index, plan) in plans.enumerated() {
            seed.append(try UpgradeWire.event(from: plan, seq: index))
        }
        return try SessionLog(id: header.id, seed: seed, header: header)
    }

    /// 写暂存:create → append(含自动补的尾标记)→ flush → close。返回暂存文件的路径。
    /// 有意不接落盘抹除器(ADR-0033 第 12 节):这里写的内容都是升级前的旧记录转出来的,
    /// 口径是旧数据不回溯改写;接了会把核对用的模型历史也抹乱。别当漏洞修。
    static func stage(root: URL, log: SessionLog) async throws -> URL {
        let persistence = try JSONLSessionPersistence(root: root)
        let handle = try await persistence.create(header: log.header, inheritedEventCount: nil)
        do {
            try await handle.append(log.snapshotEvents())
            try await handle.flush()
            try await handle.close()
        } catch {
            try? await handle.close()
            throw error
        }
        return root.appendingPathComponent("\(log.id)\(UpgradePaths.journalSuffix)")
    }
}
