package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.proto.Push
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

/** 推送通知的出口:弹一条、全撤;Android 的实现是系统通知,测试换记下每次调用的替身 */
interface PushNotifier {
    /** 来了一条推送、App 又不在前台:弹一条通知(点开直达那一轮) */
    fun show(push: Push)

    /** 回到前台(内容已经在眼前)或收摊:全撤 */
    fun withdrawAll()
}

/**
 * 推送的常驻逻辑(前台服务 [ApprovalWatchService] 在它那条连接上多挂的一条,ADR-0061;不依赖 Android 框架,好做 JVM 单元测试)。
 * 听着推送流送来的每一条:按编号认——重连后整份里补来的、弹过的不重弹;App 在前台不弹(那一轮已经在眼前)。
 * 前台时收到的不弹也不记「弹过」之外的东西:回到前台把已弹的全撤,由 [ApprovalWatch] 一并做。
 * 记得的编号有上限:进程里收到的推送不多,够用。
 */
class PushWatch(
    /** App 在不在前台:前台不弹通知 */
    private val foreground: StateFlow<Boolean>,
    private val notifier: PushNotifier,
    /** 记得多少个弹过的编号 */
    private val seenLimit: Int = SEEN_LIMIT,
) {
    /** 弹过(或前台时收到)的编号,旧 → 新 */
    private val seen = ArrayDeque<String>()

    /** 听推送流,直到作用域取消 */
    fun start(scope: CoroutineScope, pushes: Flow<Push>): Job = scope.launch { pushes.collect { receive(it) } }

    /** 一条推送到了(测试也可以直接调) */
    fun receive(push: Push) {
        if (push.pushId in seen) return
        seen.addLast(push.pushId)
        while (seen.size > seenLimit) seen.removeFirst()
        if (!foreground.value) notifier.show(push)
    }

    /** 收摊:记的编号清掉 */
    fun forget() {
        seen.clear()
    }

    private companion object {
        const val SEEN_LIMIT = 256
    }
}
