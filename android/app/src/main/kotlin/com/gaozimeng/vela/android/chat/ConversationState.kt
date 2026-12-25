package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.Draft
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.HistoryReply
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.proto.Row

/**
 * 对话页的列表状态:一份代、有序的行、翻页标记、草稿、运行状态与两处「档 + 选项表」。
 * 行、代、草稿直接用契约的消息(proto/vela/remote/v1/conversation.proto)——分组是 Mac 算好下发的,手机不另存一份事实。
 * 本地占位(发出去、还没等到 `Send` 回来的那句)不在这里,视图模型单独放,免得和流上来的真行按文字去对。
 *
 * 改动只经 [reduce](流上的一条事件)与 [applyHistory](翻页的一页),都是纯函数。
 */
data class ConversationState(
    /** 手里这份列表的代;快照来一次换一次 */
    val generation: Generation = Generation.getDefaultInstance(),
    /** 行,旧 → 新(顺序以服务端下发为准,不按行号排) */
    val rows: List<Row> = emptyList(),
    /** 前面还有没翻到的行(经 History) */
    val more: Boolean = false,
    /** 正在流式写的回复;null = 没有。总在列表末尾 */
    val draft: Draft? = null,
    /** 有一轮正在进行 */
    val running: Boolean = false,
    val permissionMode: PermissionMode = PermissionMode.PERMISSION_MODE_UNSPECIFIED,
    /** 权限档选择器的全部选项(第 7 步才画选择器,这里只存) */
    val permissionModes: List<PermissionModeOption> = emptyList(),
    val effort: Effort = Effort.EFFORT_UNSPECIFIED,
    /** 思考强度的全部档(同上,只存) */
    val efforts: List<EffortOption> = emptyList(),
) {
    /** 知道这场对话里有什么了:Mac 给过整份,或摆着上次存的那份。不知道的时候空列表不等于「还没有消息」 */
    val known: Boolean
        get() = generation.bootId.isNotEmpty()
}

/** 把流上的一条事件应用在状态上,返回新状态;规矩照契约(conversation.proto)的注释 */
fun ConversationState.reduce(event: ConversationEvent): ConversationState =
    when (event.kindCase) {
        // 整份替换:代变了丢掉旧行,重开流后即使代相同也以服务端为准
        ConversationEvent.KindCase.SNAPSHOT -> {
            val snapshot = event.snapshot
            copy(
                generation = snapshot.generation,
                rows = snapshot.rowsList,
                more = snapshot.more,
                draft = if (snapshot.hasDraft()) snapshot.draft else null,
                running = snapshot.running,
                permissionMode = snapshot.permissionMode,
                permissionModes = snapshot.permissionModesList,
                effort = snapshot.effort,
                efforts = snapshot.effortsList,
            )
        }

        ConversationEvent.KindCase.ADDED -> {
            val added = event.added
            val rows = rows
            val at =
                if (added.hasAfterId()) {
                    // after_id 给了而手里没有那一行 → 忽略
                    val i = rows.indexOfFirst { it.id == added.afterId }
                    if (i < 0) return this
                    i + 1
                } else {
                    // 插在最前而前面还有没翻到的 → 忽略,翻页时会带上它
                    if (more) return this
                    0
                }
            copy(
                rows = buildList(rows.size + 1) {
                    addAll(rows)
                    add(at, added.row)
                },
            )
        }

        // 手里有这一行就整行替换(内容与分组),没有就忽略
        ConversationEvent.KindCase.UPDATED -> {
            val row = event.updated
            val i = rows.indexOfFirst { it.id == row.id }
            if (i < 0) {
                this
            } else {
                copy(
                    rows = buildList(rows.size) {
                        addAll(rows)
                        set(i, row)
                    },
                )
            }
        }

        // 按行号删一行;手里没有就忽略(filterNot 天然跳过)
        ConversationEvent.KindCase.REMOVED -> copy(rows = rows.filterNot { it.id == event.removed })

        // 编号对得上手里草稿才追加
        ConversationEvent.KindCase.DRAFT_DELTA -> {
            val delta = event.draftDelta
            val draft = draft
            if (draft == null || draft.id != delta.id) {
                this
            } else {
                copy(draft = draft.toBuilder().setText(draft.text + delta.text).build())
            }
        }

        // 整段重设;缺省 = 撤了
        ConversationEvent.KindCase.DRAFT_RESET ->
            copy(draft = if (event.draftReset.hasDraft()) event.draftReset.draft else null)

        ConversationEvent.KindCase.RUNNING -> copy(running = event.running)
        ConversationEvent.KindCase.PERMISSION_MODE -> copy(permissionMode = event.permissionMode)
        ConversationEvent.KindCase.EFFORT -> copy(effort = event.effort)
        ConversationEvent.KindCase.KIND_NOT_SET -> this
    }

/** 翻页的一页:更早的行(旧 → 新)插到最前,more 换成回复里的 */
fun ConversationState.applyHistory(reply: HistoryReply): ConversationState =
    copy(rows = reply.rowsList + rows, more = reply.more)
