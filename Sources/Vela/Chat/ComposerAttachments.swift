import AppKit
import Session
import StatusSurface

/// 草稿里的一个附件
struct ComposerAttachment: Identifiable {
    let id = UUID()
    let attachment: InputAttachment
    /// 去重用(见 AttachmentIntake.Prepared)
    let origin: String
    /// 这一份是添加时为它写下的(粘贴的图、临时目录的副本、对方现写的文件):从草稿移除时删掉
    var written = false
    /// 系统的文件图标,添加时在后台取一次
    var icon: NSImage?
    /// 图片的缩略图,后台解好再填上
    var thumbnail: NSImage?
}

/// 附件进草稿的唯一一条路:附件按钮、拖放、粘贴都走 `add`
extension ChatInputModel {
    /// 缩略图最长边的像素(56pt 的方块按 2x)
    nonisolated static let thumbnailPixels = 160

    /// 一批接一批地加(保住顺序,去重与上限看的是上一批落定后的草稿)。没落定前发送键点不了。
    /// `owned`:这一批里为它现写的文件,没进草稿的删掉;`alreadyOver`:超上限、连写都没让写的个数
    @discardableResult
    func add(_ sources: [AttachmentSource], owned: [URL] = [], alreadyOver: Int = 0) -> Task<Void, Never> {
        guard !sources.isEmpty || alreadyOver > 0 else { return Task {} }
        pendingIntakes += 1
        let previous = intakeTail
        let generation = intakeGeneration
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await take(sources, owned: owned, alreadyOver: alreadyOver, generation: generation)
            if generation == intakeGeneration { pendingIntakes -= 1 }
        }
        intakeTail = task
        return task
    }

    private func take(_ sources: [AttachmentSource], owned: [URL], alreadyOver: Int, generation: Int) async {
        guard generation == intakeGeneration else { return owned.forEach(store.discard) }
        let store = store
        let taken = Set(attachments.map(\.origin))
        let names = Set(attachments.map(\.attachment.name))
        let capacity = AttachmentIntake.limit - attachments.count
        let outcome = await Task.detached {
            AttachmentIntake.prepare(sources, store: store, taken: taken, takenNames: names, capacity: capacity, alreadyOver: alreadyOver)
        }.value
        let kept = generation == intakeGeneration ? outcome.accepted : [] // 中途点掉了:这一批不要
        let paths = Set(kept.map(\.attachment.path))
        owned.filter { !paths.contains($0.standardizedFileURL.path) }.forEach(store.discard)
        let ownedPaths = Set(owned.map(\.standardizedFileURL.path))
        guard generation == intakeGeneration else {
            return outcome.accepted.filter(\.isCopy).forEach { store.discard(URL(fileURLWithPath: $0.attachment.path)) }
        }
        let added = kept.map { prepared in
            ComposerAttachment(attachment: prepared.attachment, origin: prepared.origin,
                               written: prepared.isCopy || ownedPaths.contains(prepared.attachment.path), icon: prepared.icon)
        }
        attachments += added
        outcome.notices.forEach(notice)
        announce(added)
        for item in added where item.attachment.kind == .image { loadThumbnail(of: item) }
    }

    private func announce(_ added: [ComposerAttachment]) {
        guard let first = added.first else { return }
        let what = added.count == 1 ? "附件 \(first.attachment.name)" : "\(added.count) 个附件"
        ScreenReader.announce("已添加\(what)", priority: .medium)
    }

    private func loadThumbnail(of item: ComposerAttachment) {
        let url = URL(fileURLWithPath: item.attachment.path)
        Task { [weak self] in
            let image = await ThumbnailLoader.shared.thumbnail(of: url, maxPixel: Self.thumbnailPixels)
            guard let self, let image, let index = attachments.firstIndex(where: { $0.id == item.id }) else { return }
            attachments[index].thumbnail = NSImage(cgImage: image, size: .zero)
        }
    }

    func removeAttachment(_ id: UUID) {
        guard let item = attachments.first(where: { $0.id == id }) else { return }
        attachments.removeAll { $0.id == id }
        // 只删这次写下的;在附件目录里不等于是这次写的(从旧消息里找来再附的那张,旧消息还用着)
        if item.written, !attachments.contains(where: { $0.attachment.path == item.attachment.path }) {
            store.discard(URL(fileURLWithPath: item.attachment.path))
        }
        ScreenReader.announce("已移除附件 \(item.attachment.name)", priority: .medium)
    }

    /// 不等了:还在存盘、还在等对方交的都不要,发送键立即恢复
    func abandonIntakes() {
        intakeGeneration += 1
        intakeTail = nil
        promiseBatches.forEach { $0.abandon() }
        promiseBatches = []
        pendingIntakes = 0
        ScreenReader.announce("已放弃接收附件", priority: .medium)
    }

    /// 等了一小会儿还没好才出「正在接收」:本地文件转眼就好,别闪一下
    func pendingChanged(from old: Int) {
        if pendingIntakes == 0 {
            receivingDelayTask?.cancel()
            showsReceiving = false
        } else if old == 0 {
            receivingDelayTask = Task { [weak self, receivingDelay] in
                do { try await Task.sleep(for: receivingDelay) } catch { return }
                self?.showsReceiving = true
            }
        }
    }
}
