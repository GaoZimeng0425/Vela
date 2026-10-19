import AppKit
import Foundation

/// nspasteboard.org 约定:剪贴板管理器(Paste/Maccy/Alfred 等)见此标记跳过记录。
/// 迁移自 spike(两轮真机验证,勿改标记串)。
internal enum PasteboardMarkers {
    static let concealed = "org.nspasteboard.ConcealedType"
    static let transient = "org.nspasteboard.TransientType"
}

/// 暂存的一个剪贴板条目(类型 + 原始字节)。`data == nil` 表示该类型当时读不回来。
internal struct PasteboardEntry: Sendable, Equatable {
    let type: String
    let data: Data?
}

/// 注入前暂存的全类型快照,注入完成后用于恢复(听写高频,不能常驻污染剪贴板)。
internal struct PasteboardSnapshot: Sendable, Equatable {
    let entries: [PasteboardEntry]
}

/// 剪贴板抽象(单测 mock 世代替身):写入带隐私标记、全类型快照、恢复。
internal protocol Pasteboarding: AnyObject, Sendable {
    /// 读当前剪贴板全部类型(注入破坏前调用)
    func snapshotAllTypes() -> PasteboardSnapshot
    /// 写入文本并打 Concealed/Transient 标记;false = 写失败(回落逐字符)
    @discardableResult
    func writeConcealed(_ text: String) -> Bool
    /// 恢复到快照内容
    func restore(_ snapshot: PasteboardSnapshot)
}

/// NSPasteboard.general 的真机薄适配。
internal final class SystemPasteboard: Pasteboarding, @unchecked Sendable {
    func snapshotAllTypes() -> PasteboardSnapshot {
        let pb = NSPasteboard.general
        let entries = (pb.types ?? []).map { type in
            PasteboardEntry(type: type.rawValue, data: pb.data(forType: type))
        }
        return PasteboardSnapshot(entries: entries)
    }

    @discardableResult
    func writeConcealed(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.string]
        types += [
            NSPasteboard.PasteboardType(PasteboardMarkers.concealed),
            NSPasteboard.PasteboardType(PasteboardMarkers.transient),
        ]
        pb.declareTypes(types, owner: nil)
        // 坑(实测):多类型写入要逐类型 setString,只写首个类型标记会丢
        guard pb.setString(text, forType: .string) else { return false }
        for t in types.dropFirst() { _ = pb.setString("", forType: t) }
        return true
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !snapshot.entries.isEmpty else { return }
        let types = snapshot.entries.map { NSPasteboard.PasteboardType($0.type) }
        pb.declareTypes(types, owner: nil)
        for entry in snapshot.entries {
            guard let data = entry.data else { continue }
            _ = pb.setData(data, forType: NSPasteboard.PasteboardType(entry.type))
        }
    }
}
