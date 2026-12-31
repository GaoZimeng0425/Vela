import AppKit
import StatusSurface
import SwiftUI

// 点指示条上的一条:跳到那句话。走法复用 ScrollGlide(终点换成那一轮的顶),判定照「看历史」
extension ChatView {
    /// 指示条那一层
    func railLayer(_ card: Anchor<CGRect>?, proxy: ScrollViewProxy) -> some View {
        MessageRailLayer(model: scrollScratch.rail, marks: MessageRail.Marks(feed.messages), card: card,
                         coverOverhang: coverOverhang, listHeight: listHeight, jump: { jump(to: $0, proxy: proxy) },
                         glide: scrollScratch.glide)
    }

    /// 让那句话停在可视范围顶上。停止跟底;停下时正好在最末(最后一轮)就照旧跟着走
    private func jump(to id: Int, proxy: ScrollViewProxy) {
        haltGlide() // 鼠标还停在点的那一条上,浮层留着
        let scratch = scrollScratch
        scratch.follow.jumpRequested()
        scratch.follow.glideBegan() // 路上的几拍是它自己走的,不认人
        scratch.rail.destination = id
        scratch.jumpTask = Task { @MainActor in
            await bringNear(id, proxy: proxy)
            guard !Task.isCancelled else { return }
            let destination: @MainActor (NSScrollView) -> CGFloat? = { list in
                scratch.rail.top(of: id, in: list).map { $0 - list.contentInsets.top }
            }
            let started = scratch.glide.start(to: destination, shouldContinue: { true }) { ending in
                switch ending {
                case .arrived: finishJump(to: destination)
                case .userTookOver:
                    scratch.follow.glideEnded(now: .now)
                    scratch.rail.destination = nil
                }
            }
            if !started { finishJump(to: destination) }
        }
    }

    /// 目标没排出来、或离得超过一屏:先直接跳过去让它排出来,开着动效时再退回一屏,只走最后这一段
    private func bringNear(_ id: Int, proxy: ScrollViewProxy) async {
        guard !Task.isCancelled, let list = scrollScratch.glide.list else { return }
        let rail = scrollScratch.rail
        showHistory(through: id)
        let from = list.contentView.bounds.minY
        let page = list.contentView.bounds.height - list.contentInsets.top - list.contentInsets.bottom
        if let top = rail.top(of: id, in: list), abs(top - list.contentInsets.top - from) <= page { return }
        proxy.scrollTo("turn-\(id)", anchor: .top)
        // 等系统把它排出来、挪过去(每眼 15 毫秒,最多 20 眼)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(15))
            if Task.isCancelled { return }
            list.layoutSubtreeIfNeeded()
            if rail.top(of: id, in: list) != nil, list.contentView.bounds.minY != from { break }
        }
        guard !ReducedMotion.isOn(), let top = rail.top(of: id, in: list) else { return }
        let target = top - list.contentInsets.top
        ScrollGlide.place(list, at: from > target ? target + page : target - page)
    }

    /// 走到了:按需排版的估值在跳的途中会变,再对几眼,停准
    private func finishJump(to destination: @escaping @MainActor (NSScrollView) -> CGFloat?) {
        let scratch = scrollScratch
        scratch.jumpTask = Task { @MainActor in
            var placed: CGFloat?
            for _ in 0..<4 {
                guard let list = scratch.glide.list, !Task.isCancelled else { break }
                list.layoutSubtreeIfNeeded()
                // 偏移不是我们上一眼摆的那个:有人动过了,不抢。不看内容高:按需排版下用户自己翻也会让它变,分不出是谁
                if let placed, abs(list.contentView.bounds.minY - placed) > 1 { break }
                if let target = destination(list) { ScrollGlide.place(list, at: target) }
                placed = list.contentView.bounds.minY
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !Task.isCancelled { jumpEnded() }
        }
    }

    private func jumpEnded() {
        let scratch = scrollScratch
        scratch.follow.glideEnded(now: .now)
        scratch.rail.destination = nil
        guard let list = scratch.glide.list else { return }
        if ScrollGlide.isAtEnd(list) { scratch.follow.latestRequested() }
    }
}
