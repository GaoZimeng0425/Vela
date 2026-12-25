package com.gaozimeng.vela.android.net

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.transformLatest

/** 断了这么久之内接得回来的,界面上不提 */
const val QUIET_DROP_MS = 5_000L

/** 连不上时「几分钟前还在线」多久跟着走一次 */
private const val OFFLINE_TICK_MS = 30_000L

/**
 * 连接的状态给人看之前捋一遍:[QUIET_DROP_MS] 内接得回来的断线不提,照旧算连着;
 * 真的连不上时带上断开的时刻,并隔一阵更新一次。Mac 明说的拒绝(令牌、来源)不等,立刻说。
 */
@OptIn(ExperimentalCoroutinesApi::class)
fun Flow<LinkState>.steady(now: () -> Long = System::currentTimeMillis): Flow<LinkState> =
    flow {
        var online: LinkState.Connected? = null
        var lostAt = 0L
        emitAll(
            transformLatest { state ->
                when (state) {
                    is LinkState.Connected -> {
                        online = state
                        lostAt = 0L
                        emit(state)
                    }

                    is LinkState.TokenRejected, is LinkState.Refused, LinkState.Disconnected -> {
                        // 到此为止:之后再连是新的一段,先前连着的不能又摆回来
                        online = null
                        lostAt = 0L
                        emit(state)
                    }

                    LinkState.Unpaired, is LinkState.Connecting, is LinkState.Unreachable -> {
                        val last = online
                        if (last != null) {
                            if (lostAt == 0L) lostAt = now()
                            val quiet = lostAt + QUIET_DROP_MS - now()
                            if (quiet > 0) {
                                emit(last)
                                delay(quiet)
                            }
                        }
                        if (state is LinkState.Unreachable && last != null) {
                            while (true) {
                                emit(state.copy(lastOnlineAt = lostAt, asOf = now()))
                                delay(OFFLINE_TICK_MS)
                            }
                        } else {
                            emit(state)
                        }
                    }
                }
            },
        )
    }
