package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalEvent
import com.gaozimeng.vela.android.proto.ApprovalEvent.KindCase
import com.gaozimeng.vela.android.proto.ApprovalRequest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Base64

/**
 * 跨端对账(proto/vela/remote/v1/testdata/approvals.json):夹具是 Mac 端用真的放行中心、真的数据源、
 * 真的服务端与客户端录下来的(那边的 ApprovalFlowFixtureTests 生成,不手改)——放行流会下发的全部内容
 * (首条整份、挂出与结局、第二条流中途打开、停机收尾),每一步还带手机此刻应有的放行状态。这里把
 * 同一条流喂给归约,逐步比:两端的客户端规矩各按契约(approvals.proto)实现一遍,在夹具上碰面。
 * 夹具里每条消息有两份写法:给人看的 proto3 JSON,和序列化后的 base64(`*_b64`)。这里读 base64 那一份
 * (工程的依赖里没有 proto3 JSON 的解析库)。经 `Answer` 的回答是一元调用、夹具里没有,那头在
 * ApprovalStreamTest 里;卡上随机的请求编号在 Mac 端写盘前换成了占位(r1、r2 …),两种写法出自同一条消息。
 */
class ApprovalFixtureTest {
    /** 仓库根下的相对路径 */
    private val fixturePath = "proto/vela/remote/v1/testdata/approvals.json"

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

    @Test
    fun recordedStreamReducesToTheRecordedPhoneState() {
        val root = Json.parseToJsonElement(locateFixture().readText()).jsonObject
        assertEquals("phone-approvals", root.getValue("scenario").jsonPrimitive.content)
        val steps = root.getValue("steps").jsonArray.map { it.jsonObject }
        assertTrue("夹具一步都没有", steps.isNotEmpty())

        var state = ApprovalState()
        var secondState = ApprovalState()
        // 流上见过的每张卡(挂出的整张,按编号;手里每张卡的内容应与服务端同编号的一致)
        val seenCards = mutableMapOf<String, ApprovalRequest>()
        val kinds = mutableSetOf<KindCase>()
        var secondOpen = false
        var ends = 0
        val decisions = mutableSetOf<ApprovalDecision>()
        steps.forEachIndexed { index, step ->
            val note = step.getValue("note").jsonPrimitive.content
            fun <T> expect(what: String, expected: T, actual: T) =
                assertEquals("第 ${index + 1} 步($note):$what", expected, actual)

            // 开了新流:首条是整份(事件顶层还带着发这条时 Mac 的时刻,kind 之外只有一个键)
            if (step.containsKey("open")) {
                val first = step.getValue("events").jsonArray.first().jsonObject
                expect("开流首条应是整份", setOf("snapshot", "serverTimeMs"), first.keys)
            }
            if (step.containsKey("open_2")) {
                val first = step.getValue("events_2").jsonArray.first().jsonObject
                expect("第二条流的开流首条应是整份", setOf("snapshot", "serverTimeMs"), first.keys)
                secondOpen = true
            }
            val events = step.getValue("events_b64").jsonArray.map { ApprovalEvent.parseFrom(bytes(it)) }
            expect("事件的两种写法条数一致", step.getValue("events").jsonArray.size, events.size)
            val events2 = step.getValue("events_2_b64").jsonArray.map { ApprovalEvent.parseFrom(bytes(it)) }
            expect("第二条流事件的两种写法条数一致", step.getValue("events_2").jsonArray.size, events2.size)
            if (secondOpen && events.isNotEmpty() && events2.isNotEmpty()) {
                // 两条流各收各的,同一笔:同一拍之后在等的卡收敛到同一份
                expect("两条流收同样的事件", events, events2)
            }
            events.forEach { event ->
                kinds += event.kindCase
                // 服务端下发的整张卡按编号记下(整份与挂出都带):手里每张卡应与同编号的那张一致
                when (event.kindCase) {
                    KindCase.SNAPSHOT -> event.snapshot.pendingList.forEach { seenCards[it.requestId] = it }
                    KindCase.PENDING -> seenCards[event.pending.requestId] = event.pending
                    KindCase.RESOLVED -> decisions += event.resolved.decision
                    else -> Unit
                }
                // 收到时刻拨成 Mac 时刻 + 120(本机快 120 毫秒,校正后 serverOffsetMs 恒为 120)
                state = state.applyEvent(event, receivedAtMs = event.serverTimeMs + 120)
            }
            events2.forEach { event -> secondState = secondState.applyEvent(event, receivedAtMs = event.serverTimeMs + 120) }

            val after = step.getValue("after").jsonObject
            val pendingIds = after.getValue("pending").jsonArray.map { it.jsonPrimitive.content }
            expect("在等的卡(按挂出先后)", pendingIds, state.pending.map { it.requestId })
            val endings = after.getValue("endings").jsonArray.map { it.jsonObject }
            expect("留着的结局的编号", endings.map { it.getValue("request_id").jsonPrimitive.content }, state.endings.map { it.resolved.requestId })
            expect("结局那句(Mac 写好的)", endings.map { it.getValue("text").jsonPrimitive.content }, state.endings.map { it.resolved.text })
            expect("有没有在答的", after.getValue("has_pending").jsonPrimitive.boolean, state.pending.isNotEmpty())
            // 手里每张卡的内容与服务端同编号的一致(卡只在服务端产生,手机不改)
            state.pending.forEach { card -> expect("手里卡的内容与同编号的那张一致", seenCards[card.requestId], card) }
            if (secondOpen) {
                expect("第二条流的在等的卡与第一条收敛", pendingIds, secondState.pending.map { it.requestId })
            }

            if (step.containsKey("stream_ended")) {
                // 流收尾:手里的状态不动,重开后的整份才换
                val end = step.getValue("stream_ended").jsonObject
                expect("收尾的码", "UNAVAILABLE", end.getValue("code").jsonPrimitive.content)
                expect("收尾的 reason", "stream_cancelled", end.getValue("reason").jsonPrimitive.content)
                ends += 1
            }
            if (step.containsKey("stream_ended_2")) {
                val end = step.getValue("stream_ended_2").jsonObject
                expect("第二条流收尾的码", "UNAVAILABLE", end.getValue("code").jsonPrimitive.content)
                expect("第二条流收尾的 reason", "stream_cancelled", end.getValue("reason").jsonPrimitive.content)
            }
        }

        // 夹具该走到的事件种类都要在(少了一种,对账就漏了一块)
        assertEquals(
            "夹具走到的事件种类",
            setOf(KindCase.SNAPSHOT, KindCase.PENDING, KindCase.RESOLVED),
            kinds,
        )
        assertEquals("停机收尾一次(两条流一起)", 1, ends)
        // 高危的、能始终允许的、含前台的卡与「允许」「始终允许」的结局都要在夹具里
        val cards = seenCards.values
        assertTrue("缺能始终允许的卡", cards.any { it.hasAlwaysScope() && !it.onceAlsoRemembers })
        assertTrue("缺高危卡", cards.any { !it.hasAlwaysScope() })
        assertTrue("缺含前台的卡", cards.any { it.onceAlsoRemembers })
        assertTrue("缺「允许」的结局", ApprovalDecision.APPROVAL_DECISION_ALLOW in decisions)
        assertTrue("缺「始终允许」的结局", ApprovalDecision.APPROVAL_DECISION_ALWAYS in decisions)
    }
}
