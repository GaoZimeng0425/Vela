package com.gaozimeng.vela.android.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.compose.ui.geometry.Rect
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.proto.AssistantReply
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowGrouping
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.ToolCall
import com.gaozimeng.vela.android.proto.ToolStatus
import com.gaozimeng.vela.android.proto.TurnHeader
import com.gaozimeng.vela.android.proto.UserInput
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow

/** 对话页几套测试共用的行与模型:流不开,状态就是种进去的那一份 */

internal class NoMacLink : RemoteLink {
    override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
    override val session = MutableStateFlow<RemoteSession?>(null)

    override fun start(pairing: Pairing) {}

    override fun stop() {}
}

internal fun chatWith(
    scope: CoroutineScope,
    state: ConversationState,
): ChatModel = ChatModel(scope, ConversationStream(scope, NoMacLink(), initialState = state))

private fun grouped(
    placement: RowPlacement,
    turnId: Long,
    header: TurnHeader? = null,
): RowGrouping =
    RowGrouping
        .newBuilder()
        .setPlacement(placement)
        .setTurnId(turnId)
        .apply { header?.let { setTurn(it) } }
        .build()

/** 跑完的一轮的组头 */
internal fun doneHeader(label: String): TurnHeader =
    TurnHeader.newBuilder().setRunning(false).setHasFinalReply(true).setLabel(label).build()

internal fun saidRow(
    id: Long,
    text: String,
    turnId: Long = id,
    header: TurnHeader? = null,
): Row =
    Row
        .newBuilder()
        .setId(id)
        .setUser(UserInput.newBuilder().setText(text))
        .setGrouping(grouped(RowPlacement.ROW_PLACEMENT_SHOWN, turnId, header))
        .build()

internal fun replyRow(
    id: Long,
    text: String,
    turnId: Long = id,
): Row =
    Row
        .newBuilder()
        .setId(id)
        .setAssistant(AssistantReply.newBuilder().setMarkdown(text))
        .setGrouping(grouped(RowPlacement.ROW_PLACEMENT_SHOWN, turnId))
        .build()

/** 过程里的一步(不合组) */
internal fun stepRow(
    id: Long,
    action: String,
    turnId: Long,
): Row =
    Row
        .newBuilder()
        .setId(id)
        .setTool(ToolCall.newBuilder().setCallId("call-$id").setName(action).setAction(action).setStatus(ToolStatus.TOOL_STATUS_OK))
        .setGrouping(grouped(RowPlacement.ROW_PLACEMENT_PROCESS, turnId))
        .build()

/** 铺得满几屏的长回复 */
internal fun longReplies(count: Int): List<Row> =
    (1L..count).map { replyRow(it, "第 $it 段:" + "字滚到顶栏与输入条身后也不能和它们的字叠在一起。".repeat(6)) }

/** 把整页画进一张位图。captureToImage 走硬件拷贝,对话页在替身里等不到结果 */
internal fun ComponentActivity.drawPage(): Bitmap {
    val page = findViewById<ViewGroup>(android.R.id.content)
    return Bitmap.createBitmap(page.width, page.height, Bitmap.Config.ARGB_8888).also { page.draw(Canvas(it)) }
}

/** [where] 里最亮的那个像素多亮(0–255) */
internal fun Bitmap.brightest(where: Rect): Int {
    var most = 0
    for (y in where.top.toInt() until where.bottom.toInt()) {
        for (x in where.left.toInt() until where.right.toInt()) most = maxOf(most, getPixel(x, y) and 0xFF)
    }
    return most
}
