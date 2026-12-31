import AppKit
import SwiftUI

/// 消息列表从第几块排起。列表里排出来的每一块都是实打实量过的高:按需排版的列表靠估,过程一收起、来几轮很短的就估错,
/// 把列表停在一段没有内容的地方(2026-12-31 复现:真高 10236,估成 24382,窗口整个空白)。全排又太重,所以只排最近的
enum ChatHistory {
    /// 停在底时至少留这么多块
    static let recent = 30
    /// 一回收走这么多块
    static let batch = 10
    /// 往上翻一回接上这么多块:一块要排十几毫秒,接多了翻着会顿一下
    static let step = 3

    /// 停在底时从第几块排起:整批整批地收,不是每来一轮就动一次顶上
    static func start(count: Int) -> Int {
        max(0, count - recent) / batch * batch
    }
}

// 往上翻到头接着排更早的,回到底部再收走:都只动可视范围上面的内容,看着的那几行留在原处
extension ChatView {
    /// 此刻从第几块排起。还没定过(刚打开、刚换了一场对话)时按停在底算
    func historyStart(count: Int) -> Int {
        min(listStart ?? .max, ChatHistory.start(count: count))
    }

    private var blocks: [ChatTurns.Block] { ChatTurns.blocks(messages: feed.messages, isRunning: feed.isRunning) }

    /// 按停在底定下来。之后来了新的一轮,顶上也先不动,等 adjustHistory 收
    func resetHistory() {
        listStart = ChatHistory.start(count: blocks.count)
    }

    /// 几何变了一拍:翻到离顶不到一屏就接上一批,跟着底走时把多出来的收走。接一次又会有一拍,不够一屏的接着来。
    /// 放到下一拍做:这一拍 SwiftUI 正在更新,不能在里面再逼它排版
    func adjustHistory(_ geometry: ScrollGeometry) {
        let scratch = scrollScratch
        guard !scratch.historyPending, !scratch.follow.isGliding else { return }
        let nearTop = geometry.contentOffset.y + geometry.contentInsets.top < geometry.containerSize.height
        guard scratch.follow.follows ? scratch.atEnd : nearTop && listStart != 0 else { return }
        scratch.historyPending = true
        Task { @MainActor in
            scratch.historyPending = false
            guard !scratch.follow.isGliding else { return }
            let count = blocks.count, start = historyStart(count: count)
            if !scratch.follow.follows {
                moveHistoryStart(to: max(0, start - ChatHistory.step))
            } else if scratch.atEnd {
                moveHistoryStart(to: ChatHistory.start(count: count))
            }
        }
    }

    /// 要跳到的那一轮还没排的话,连它上面几轮一起排出来
    func showHistory(through turn: Int) {
        let blocks = blocks
        guard let index = blocks.firstIndex(where: { $0.firstID == turn }), index < historyStart(count: blocks.count) else { return }
        moveHistoryStart(to: max(0, index - ChatHistory.step))
    }

    /// 换个起点,当场排好,再把列表挪回离最末同样远的地方:变的只有上面,看着的那几行就没动
    private func moveHistoryStart(to start: Int) {
        guard start != listStart, let list = scrollScratch.glide.list, let document = list.documentView else { return }
        let offset = list.contentView.bounds.minY
        let height = document.frame.height
        listStart = start
        list.window?.contentView?.layoutSubtreeIfNeeded()
        let shift = document.frame.height - height
        guard shift != 0 else { return }
        scrollScratch.follow.contentShifted(by: shift)
        ScrollGlide.place(list, at: offset + shift)
    }
}
