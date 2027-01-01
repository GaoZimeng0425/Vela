package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.proto.Question
import com.gaozimeng.vela.android.questions.QuestionAnswerer
import com.gaozimeng.vela.android.questions.QuestionCenter
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch

/** 提问通知的出口;Android 的实现是系统通知,测试换记录的替身 */
interface QuestionNotifier {
    fun show(question: Question)

    /** 撤掉提问通知,只留 [requestId] 那一张(null = 全撤) */
    fun keepOnly(requestId: String?)
}

/**
 * 常驻服务里提问的那一半:把提问流接进 [QuestionCenter],通知跟着在等的那张走——后台来了弹一张;
 * 别处答了、跳过了、到点了、重连后的整份里没有了就撤;回前台全撤(卡在眼前)。
 */
class QuestionWatch(
    private val center: QuestionCenter,
    private val notifier: QuestionNotifier,
    private val foreground: StateFlow<Boolean>,
    private val streamFactory: (CoroutineScope, RemoteLink) -> QuestionAnswerer,
) {
    /** 弹过的那张:用户划掉的不再弹一遍 */
    private var shownId: String? = null

    /** [scope] 随连接一起收 */
    fun start(
        scope: CoroutineScope,
        link: RemoteLink,
    ) {
        center.attach(streamFactory(scope, link))
        scope.launch {
            combine(center.view, foreground) { view, front -> view.state to front }
                .collect { (state, front) ->
                    val card = state.pending
                    when {
                        front -> {
                            notifier.keepOnly(null)
                            shownId = null
                        }

                        // 还没收到整份:不知道 Mac 上在等什么,挂着的通知先不动
                        !state.synced -> Unit

                        else -> {
                            notifier.keepOnly(card?.requestId)
                            if (card != null && card.requestId != shownId) notifier.show(card)
                            shownId = card?.requestId
                        }
                    }
                }
        }
    }

    /** 换连接、解除配对 */
    fun stop() {
        shownId = null
        center.detach()
        notifier.keepOnly(null)
    }
}
