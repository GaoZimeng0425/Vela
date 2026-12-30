import Foundation

/// 钉住的元素:句柄 + 钉时读到的角色与标签(已按隐私规则清洗)+ 指纹(ADR-0057,可 nil)。
struct PinnedEntry {
    /// 句柄可换:ref 失效按特征重找到唯一命中时改绑(钉表与表的句柄同换,摘要沿用第一次的)
    var handle: AXElementHandle
    let role: String
    let label: String
    /// 指纹(nil = 不重找:菜单角色是瞬态的,或没存成——路径角色与标识只在部分钉法里有)
    let fingerprint: ElementFingerprint?

    init(handle: AXElementHandle, role: String, label: String, fingerprint: ElementFingerprint? = nil) {
        self.handle = handle
        self.role = role
        self.label = label
        self.fingerprint = fingerprint
    }
}

/// 指点钉住表(ADR-0019,纯数据):ref → 钉住的条目 + 还钉着它的批。
/// 双归属:一个元素可被多批同钉(按住说话那路与对话窗口那路各一批互不知情);
/// 放掉一批只摘走它的归属,最后一个归属走了才整条摘出(连 ref 与元素一起解钉,由 `AXSnapshotter` 落实)。
/// 测试直接打它;`AXSnapshotter` 本体要真 AX,测不动
struct PointingPinTable {
    struct Entry {
        /// brief 可换(句柄):重找改绑时同换(ADR-0057)
        var brief: PinnedEntry
        var owners: Set<UInt64>
    }

    private(set) var entries: [String: Entry] = [:]

    /// 钉住:同 ref 再钉是添一个归属(摘要沿用第一次的——同一元素读出来是同一句话)
    mutating func pin(ref: String, owner: UInt64, brief: PinnedEntry) {
        if var entry = entries[ref] {
            entry.owners.insert(owner)
            entries[ref] = entry
        } else {
            entries[ref] = Entry(brief: brief, owners: [owner])
        }
    }

    /// 放掉一批的归属:失去最后一个归属的整条摘出,连 ref 一起返回;别的批钉着的照旧
    mutating func release(_ owner: UInt64) -> [(ref: String, brief: PinnedEntry)] {
        var dropped: [(ref: String, brief: PinnedEntry)] = []
        for (ref, var entry) in entries {
            guard entry.owners.remove(owner) != nil else { continue }
            if entry.owners.isEmpty {
                entries.removeValue(forKey: ref)
                dropped.append((ref, entry.brief))
            } else {
                entries[ref] = entry
            }
        }
        return dropped
    }

    /// 重找改绑(ADR-0057 决定 3):句柄同换,归属与指纹不动;还在钉着才换(返回 false)
    mutating func rebind(ref: String, handle: AXElementHandle) -> Bool {
        guard entries[ref] != nil else { return false }
        entries[ref]?.brief.handle = handle
        return true
    }

    /// 换表合并用:ref → 钉住的条目(不看归属——只要还有一批钉着,它就进表与观察)
    var briefs: [String: PinnedEntry] { entries.mapValues(\.brief) }

    var isEmpty: Bool { entries.isEmpty }
}
