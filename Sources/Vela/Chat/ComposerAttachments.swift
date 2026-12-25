import AppKit
import Session

/// 草稿里的一个附件
struct ComposerAttachment: Identifiable {
    let id = UUID()
    let attachment: InputAttachment
    /// 去重用(见 AttachmentIntake.Prepared)
    let origin: String
    /// 图片的缩略图,后台解好再填上
    var thumbnail: NSImage?
}

/// 附件进草稿的唯一一条路:附件按钮、拖放、粘贴都走 `add`
extension ChatInputModel {
    /// 缩略图最长边的像素(56pt 的方块按 2x)
    nonisolated static let thumbnailPixels = 160

    /// 一批接一批地加(保住顺序,去重与上限看的是上一批落定后的草稿)。没落定前发送键点不了
    @discardableResult
    func add(_ sources: [AttachmentSource]) -> Task<Void, Never> {
        guard !sources.isEmpty else { return Task {} }
        pendingIntakes += 1
        let previous = intakeTail
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await take(sources)
            pendingIntakes -= 1
        }
        intakeTail = task
        return task
    }

    private func take(_ sources: [AttachmentSource]) async {
        let store = store
        let taken = Set(attachments.map(\.origin))
        let capacity = AttachmentIntake.limit - attachments.count
        let outcome = await Task.detached {
            AttachmentIntake.prepare(sources, store: store, taken: taken, capacity: capacity)
        }.value
        let added = outcome.accepted.map { ComposerAttachment(attachment: $0.attachment, origin: $0.origin) }
        attachments += added
        outcome.notices.forEach(notice)
        for item in added where item.attachment.kind == .image { loadThumbnail(of: item) }
    }

    private func loadThumbnail(of item: ComposerAttachment) {
        let url = URL(fileURLWithPath: item.attachment.path)
        Task { [weak self] in
            let image = await Task.detached { AttachmentIntake.thumbnail(of: url, maxPixel: Self.thumbnailPixels) }.value
            guard let self, let image, let index = attachments.firstIndex(where: { $0.id == item.id }) else { return }
            attachments[index].thumbnail = NSImage(cgImage: image, size: .zero)
        }
    }

    func removeAttachment(_ id: UUID) {
        attachments.removeAll { $0.id == id }
    }
}
