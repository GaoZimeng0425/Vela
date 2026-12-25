import AppKit

/// 文件承诺(「照片」、邮件这类拖出来的不是现成文件,要对方现写):写进自己的附件目录,写完当文件加
extension ChatInputModel {
    /// 对方多久不交就不等了:等着的时候发送键点不了
    static let promiseTimeout: Duration = .seconds(60)

    func receive(_ receivers: [NSFilePromiseReceiver]) {
        for receiver in receivers {
            do {
                let directory = try store.makeDirectory()
                let deliver = expectDeliveries(max(1, receiver.fileTypes.count), timeout: Self.promiseTimeout)
                // 回调在后台队列:必须标 @Sendable,不然它跟着这里的 MainActor 隔离,一回调就崩
                receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: OperationQueue()) { @Sendable url, error in
                    let failure = error?.localizedDescription
                    Task { @MainActor in deliver(url, failure) }
                }
            } catch {
                notice("附件没加上:\(error.localizedDescription)")
            }
        }
    }

    /// 记下在等几个文件,交回「到了一个」的回调。超时之后到的不再收
    func expectDeliveries(_ count: Int, timeout: Duration) -> @MainActor (URL, String?) -> Void {
        let batch = PromiseBatch(remaining: count)
        pendingIntakes += 1
        batch.timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return } // 都到齐了
            guard let self, batch.remaining > 0 else { return }
            batch.remaining = 0
            pendingIntakes -= 1
            notice("拖来的文件一直没交过来,不等了。可以先存到访达里再添加")
        }
        return { [weak self] url, failure in
            guard let self, batch.remaining > 0 else { return }
            batch.remaining -= 1
            take(delivered: url, failure: failure)
            if batch.remaining == 0 {
                batch.timer?.cancel()
                pendingIntakes -= 1
            }
        }
    }

    private func take(delivered url: URL, failure: String?) {
        if let failure { return notice("附件没加上:\(failure)") }
        do {
            try store.secure(url)
            add([.file(url)])
        } catch {
            notice("「\(url.lastPathComponent)」不是普通文件,没加")
        }
    }
}

@MainActor
private final class PromiseBatch {
    var remaining: Int
    var timer: Task<Void, Never>?

    init(remaining: Int) {
        self.remaining = remaining
    }
}
