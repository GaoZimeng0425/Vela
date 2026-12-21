package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.ListFinishedTasksReply
import com.gaozimeng.vela.android.proto.ListFinishedTasksRequest
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskEvent
import com.gaozimeng.vela.android.proto.TaskEvent.KindCase
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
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
 * 跨端对账(proto/vela/remote/v1/testdata/tasks.json):夹具是 Mac 端用真的任务看板、真的适配器、
 * 真的服务端与客户端录下来的(那边的 TaskFlowFixtureTests 生成,不手改)——任务流会下发的全部内容
 * (首条整份、卡变推整份、翻已结束卡、停机收尾),每一步还带手机此刻应有的看板。这里把同一条流喂给
 * 归约与翻页,逐步比:两端的客户端规矩各按契约(tasks.proto)实现一遍,在夹具上碰面。
 * 夹具里每条消息有两份写法:给人看的 proto3 JSON,和序列化后的 base64(`*_b64`)。这里读 base64 那一份
 * (工程的依赖里没有 proto3 JSON 的解析库)。停止与取整份是一元调用、夹具里没有,那头在
 * TaskStreamTest 里;翻页的游标里编着 Vela 本次启动的标识,Mac 端写盘前换成了占位(cursor-1 …)。
 */
class TaskFixtureTest {
    /** 仓库根下的相对路径 */
    private val fixturePath = "proto/vela/remote/v1/testdata/tasks.json"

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
    fun recordedStreamReducesToTheRecordedBoardState() {
        val root = Json.parseToJsonElement(locateFixture().readText()).jsonObject
        assertEquals("phone-tasks", root.getValue("scenario").jsonPrimitive.content)
        val steps = root.getValue("steps").jsonArray.map { it.jsonObject }
        assertTrue("夹具一步都没有", steps.isNotEmpty())

        var state = TaskState()
        // 流上见过的每张卡的最新 version:同一张卡只许越推越大(重复或过时的服务端就不该发)
        val versions = mutableMapOf<String, Long>()
        val kinds = mutableSetOf<KindCase>()
        var pages = 0
        var ends = 0
        steps.forEachIndexed { index, step ->
            val note = step.getValue("note").jsonPrimitive.content
            fun <T> expect(what: String, expected: T, actual: T) =
                assertEquals("第 ${index + 1} 步($note):$what", expected, actual)

            // 开了新流:首条是整份,带几张已结束的写明在 open 里
            if (step.containsKey("open")) {
                val first = step.getValue("events").jsonArray.first().jsonObject
                expect("开流首条应是整份", "snapshot", first.keys.single())
                val open = step.getValue("open").jsonObject
                expect("首条整份带几张已结束的", open.getValue("finished_limit").jsonPrimitive.long.toInt(), 2)
            }
            val events = step.getValue("events_b64").jsonArray.map { TaskEvent.parseFrom(bytes(it)) }
            expect("事件的两种写法条数一致", step.getValue("events").jsonArray.size, events.size)
            events.forEach { event ->
                kinds += event.kindCase
                if (event.kindCase == KindCase.UPDATED) {
                    val card = event.updated
                    versions[card.taskId]?.let { seen ->
                        expect(
                            "卡 ${card.taskId} 的 version 只许比流上见过的更大(只收更大,过时的丢)",
                            true,
                            card.version > seen,
                        )
                    }
                    versions[card.taskId] = card.version
                    // 流上的卡只带尾部 20 步(steps 是尾部,step_count 是总数)
                    expect("卡 ${card.taskId} 在流的步数至多 20", true, card.stepsCount <= 20)
                    expect("卡 ${card.taskId} 在手的步数盖不住总数", true, card.stepsCount <= card.stepCount)
                }
                state = state.reduce(event)
            }
            step["finished"]?.let { element ->
                val finished = element.jsonObject
                val request = ListFinishedTasksRequest.parseFrom(bytes(finished.getValue("request_b64")))
                val reply = ListFinishedTasksReply.parseFrom(bytes(finished.getValue("reply_b64")))
                expect("翻页带的游标应是手里的游标", state.finishedCursor, request.cursor)
                state = state.applyFinishedPage(reply)
                pages += 1
            }
            if (step.containsKey("stream_ended")) {
                // 流收尾:手里的看板不动,重开后的整份才换
                val end = step.getValue("stream_ended").jsonObject
                expect("收尾的码", "UNAVAILABLE", end.getValue("code").jsonPrimitive.content)
                expect("收尾的 reason", "stream_cancelled", end.getValue("reason").jsonPrimitive.content)
                ends += 1
            }

            val after = step.getValue("after").jsonObject
            val cards = after.getValue("cards").jsonArray.map { it.jsonObject }
            expect("手里的卡(建卡先后,updated 原地替换、没见过的追加在尾)", cards.map { it.getValue("task_id").jsonPrimitive.content }, state.cards.map { it.taskId })
            cards.forEachIndexed { i, card ->
                val hand = state.cards[i]
                expect("卡 ${hand.taskId} 的 version", card.getValue("version").jsonPrimitive.long, hand.version)
                expect("卡 ${hand.taskId} 的列", TaskColumn.forNumber(card.getValue("column").jsonPrimitive.long.toInt()), hand.column)
                expect("卡 ${hand.taskId} 一共几步", card.getValue("step_count").jsonPrimitive.long.toInt(), hand.stepCount)
                expect("卡 ${hand.taskId} 在手的步数(流上只带尾部时比总数少)", card.getValue("steps_in_hand").jsonPrimitive.long.toInt(), hand.stepsCount)
            }
            expect("翻出来的更早已结束卡(旧 → 新)", after.getValue("older_finished").jsonArray.map { it.jsonPrimitive.content }, state.olderFinished.map { it.taskId })
            expect("更早的还有没有(最后一页的 more)", after.getValue("older_more").jsonPrimitive.boolean, state.olderMore)
            expect("首条说更早还有没有", after.getValue("more_finished").jsonPrimitive.boolean, state.moreFinished)
            expect("有没有下一个游标", after.getValue("has_cursor").jsonPrimitive.boolean, state.finishedCursor.isNotEmpty())
        }

        // 夹具该走到的事件种类都要在(少了一种,对账就漏了一块)
        assertEquals("夹具走到的事件种类", setOf(KindCase.SNAPSHOT, KindCase.UPDATED), kinds)
        assertEquals("顺着游标翻到头,翻过一页", 1, pages)
        assertEquals("停机收尾一次", 1, ends)
    }
}
