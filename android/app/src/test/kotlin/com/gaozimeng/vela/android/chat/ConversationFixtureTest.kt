package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationEvent.KindCase
import com.gaozimeng.vela.android.proto.Draft
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.HistoryReply
import com.gaozimeng.vela.android.proto.HistoryRequest
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.RowPlacement
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Base64

/**
 * 跨端对账(proto/vela/remote/v1/testdata/conversation.json):夹具是 Mac 端用真的消息列表、真的服务端与
 * 客户端录下来的(那边的 ConversationFlowFixtureTests 生成,不手改)——开一条对话流会下发的全部事件、
 * 翻页的请求与回复、流的收尾与重开,每一步还带手机此刻应有的列表。这里把同一条流喂给归约,逐步比:
 * 两端的客户端规矩各按契约(conversation.proto)实现一遍,在夹具上碰面。
 * 夹具里每条消息有两份写法:给人看的 proto3 JSON,和序列化后的 base64(`*_b64`)。这里读 base64 那一份
 * (工程的依赖里没有 proto3 JSON 的解析库)。
 * 发话与停止是一元调用、夹具里没有,那头的重发与编号在 ChatModelTest、ConversationStreamTest 里
 */
class ConversationFixtureTest {
    /** 仓库根下的相对路径 */
    private val fixturePath = "proto/vela/remote/v1/testdata/conversation.json"

    /** 从测试进程的工作目录往上找,直到仓库根 */
    private fun locateFixture(): File {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir != null) {
            val candidate = File(dir, fixturePath)
            if (candidate.isFile) return candidate
            dir = dir.parentFile
        }
        error("找不到 $fixturePath(从 ${System.getProperty("user.dir")} 往上找过)")
    }

    /** 夹具里一条序列化后的消息(`*_b64`) */
    private fun bytes(element: JsonElement): ByteArray = Base64.getDecoder().decode(element.jsonPrimitive.content)

    /** 这一条列表项盖住的行(工具组里的行算在组里);组头、草稿、「进行中」这些不盖行 */
    private fun coveredIds(item: FeedItem): List<Long> =
        when (item) {
            is FeedItem.RowItem -> listOf(item.row.id)
            is FeedItem.ToolGroup -> item.rows.map { it.id }
            else -> emptyList()
        }

    /** after.draft:null = 没有草稿 */
    private fun draft(element: JsonElement?): Draft? =
        when (element) {
            null, is JsonNull -> null
            else ->
                element.jsonObject.let {
                    Draft
                        .newBuilder()
                        .setId(it.getValue("id").jsonPrimitive.long)
                        .setText(it.getValue("text").jsonPrimitive.content)
                        .build()
                }
        }

    @Test
    fun recordedStreamReducesToTheRecordedPhoneState() {
        val root = Json.parseToJsonElement(locateFixture().readText()).jsonObject
        assertEquals("phone-conversation", root.getValue("scenario").jsonPrimitive.content)
        val steps = root.getValue("steps").jsonArray.map { it.jsonObject }
        assertTrue("夹具一步都没有", steps.isNotEmpty())

        var state = ConversationState()
        val kinds = mutableSetOf<KindCase>()
        var ends = 0
        var pages = 0
        var sawToolGroup = false
        steps.forEachIndexed { index, step ->
            val note = step.getValue("note").jsonPrimitive.content
            fun <T> expect(what: String, expected: T, actual: T) =
                assertEquals("第 ${index + 1} 步($note):$what", expected, actual)

            // 开了新流:首条是整份
            if (step.containsKey("open")) {
                val first = step.getValue("events").jsonArray.first().jsonObject
                assertEquals("第 ${index + 1} 步($note):开流首条应是整份", "snapshot", first.keys.single())
            }
            val events =
                step.getValue("events_b64").jsonArray.map { ConversationEvent.parseFrom(bytes(it)) }
            expect("事件的两种写法条数一致", step.getValue("events").jsonArray.size, events.size)
            events.forEach { event ->
                kinds += event.kindCase
                state = state.reduce(event)
            }
            step["history"]?.let { element ->
                val history = element.jsonObject
                val request = HistoryRequest.parseFrom(bytes(history.getValue("request_b64")))
                val reply = HistoryReply.parseFrom(bytes(history.getValue("reply_b64")))
                expect("翻页带的代应是手里的代", state.generation, request.generation)
                expect("翻页的游标应是手机上最上面那一行", state.rows.first().id, request.beforeId)
                state = state.applyHistory(reply)
                pages += 1
            }
            if (step.containsKey("stream_ended")) {
                // 流收尾:手里的列表不动,重开后的整份才换
                val end = step.getValue("stream_ended").jsonObject
                expect("收尾的码", "UNAVAILABLE", end.getValue("code").jsonPrimitive.content)
                expect("收尾的 reason", "conversation_switched", end.getValue("reason").jsonPrimitive.content)
                ends += 1
            }

            val after = step.getValue("after").jsonObject
            // 样例里的随机编号在 Mac 端写盘前换成了占位(会话编号 c1、c2 …,本次启动的编号 boot-1),两种写法出自同一条消息
            expect("代里的对话编号", after.getValue("generation").jsonPrimitive.content, state.generation.conversationId)
            expect("代里的启动编号", "boot-1", state.generation.bootId)
            expect("行", after.getValue("row_ids").jsonArray.map { it.jsonPrimitive.long }, state.rows.map { it.id })
            expect("more", after.getValue("more").jsonPrimitive.boolean, state.more)
            expect("草稿", draft(after["draft"]), state.draft)
            expect("在跑", after.getValue("running").jsonPrimitive.boolean, state.running)
            expect(
                "权限档",
                PermissionMode.forNumber(after.getValue("permission_mode").jsonPrimitive.long.toInt()),
                state.permissionMode,
            )
            expect(
                "思考强度",
                Effort.forNumber(after.getValue("effort").jsonPrimitive.long.toInt()),
                state.effort,
            )
            // 这一步的列表按 Mac 下发的分组拼得出来:一轮都点开时手里的每一行恰好出现一次(收进工具组的行
            // 算在组里,次序不变);都收起时露在外面的行(散行与 SHOWN)一行不少;草稿与「进行中」另画,在末尾
            val turnIDs = state.rows.filter { it.grouping.hasTurn() }.map { it.grouping.turnId }.toSet()
            val spread = buildFeed(state, pending = emptyList(), notice = null, expanded = turnIDs)
            expect("一轮都点开时列表里的行", state.rows.map { it.id }, spread.flatMap(::coveredIds))
            val collapsed = buildFeed(state, pending = emptyList(), notice = null, expanded = emptySet())
            val outsideIDs =
                state.rows
                    .filter { it.grouping.placement != RowPlacement.ROW_PLACEMENT_PROCESS }
                    .map { it.id }
            expect("都收起时露在外面的行", outsideIDs, collapsed.flatMap(::coveredIds).filter { it in outsideIDs })
            expect("草稿", state.draft?.text, collapsed.filterIsInstance<FeedItem.Draft>().singleOrNull()?.text)
            expect("「进行中」", state.running, collapsed.any { it is FeedItem.Running })
            sawToolGroup = sawToolGroup || state.rows.any { it.grouping.hasToolGroup() }
        }

        // 夹具该走到的事件种类都要在(少了一种,对账就漏了一块);思考强度只在设置页改,这里没走到
        assertEquals(
            "夹具走到的事件种类",
            setOf(
                KindCase.SNAPSHOT,
                KindCase.ADDED,
                KindCase.UPDATED,
                KindCase.REMOVED,
                KindCase.DRAFT_DELTA,
                KindCase.DRAFT_RESET,
                KindCase.RUNNING,
                KindCase.PERMISSION_MODE,
            ),
            kinds,
        )
        assertEquals("换了一场对话收尾一次", 1, ends)
        assertEquals("翻过一页", 1, pages)
        assertTrue("夹具里要有工具组", sawToolGroup)
    }
}
