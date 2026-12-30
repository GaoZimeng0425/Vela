package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.proto.Push
import com.gaozimeng.vela.android.proto.PushEvent
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Base64

/**
 * 跨端对账(proto/vela/remote/v1/testdata/pushes.json,ADR-0061):夹具是 Mac 端用真的数据源、真的服务端与客户端
 * 录下来的(那边的 PushFlowFixtureTests 生成,不手改)——推送流会下发的全部内容(首条整份、新推的、第二条流中途打开、
 * 停机收尾),每一步还带后台里的手机此刻记得的编号。这里把同一条流喂给 [PushWatch],逐步比。
 * 夹具里每条消息有两份写法,这里读 base64 那一份(`*_b64`;工程的依赖里没有 proto3 JSON 的解析库)。
 */
class PushFixtureTest {
    private val fixturePath = "proto/vela/remote/v1/testdata/pushes.json"

    /** 记下弹了哪些的替身 */
    private class RecordingNotifier : PushNotifier {
        val shown = mutableListOf<String>()

        override fun show(push: Push) {
            shown += push.pushId
        }

        override fun withdrawAll() = Unit
    }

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

    private fun bytes(element: JsonElement): ByteArray = Base64.getDecoder().decode(element.jsonPrimitive.content)

    /** 一条事件里的推送(整份里的几条,或新推的一条) */
    private fun PushEvent.pushes(): List<Push> =
        when (kindCase) {
            PushEvent.KindCase.SNAPSHOT -> snapshot.pushesList
            PushEvent.KindCase.POSTED -> listOf(posted)
            else -> emptyList()
        }

    @Test
    fun recordedStreamShowsThePhoneWhatTheMacRecorded() {
        val root = Json.parseToJsonElement(locateFixture().readText()).jsonObject
        assertEquals("phone-pushes", root.getValue("scenario").jsonPrimitive.content)
        val steps = root.getValue("steps").jsonArray.map { it.jsonObject }
        assertTrue("夹具一步都没有", steps.isNotEmpty())

        // 后台里的两台手机(第二条流中途打开)
        val background = MutableStateFlow(false)
        val firstNotifier = RecordingNotifier()
        val secondNotifier = RecordingNotifier()
        val first = PushWatch(background, firstNotifier)
        var second: PushWatch? = null
        val kinds = mutableSetOf<String>()

        steps.forEachIndexed { index, step ->
            val note = step.getValue("note").jsonPrimitive.content
            fun <T> expect(what: String, expected: T, actual: T) =
                assertEquals("第 ${index + 1} 步($note):$what", expected, actual)

            if (step.containsKey("open")) {
                val firstEvent = step.getValue("events").jsonArray.first().jsonObject
                expect("开流首条应是整份", setOf("snapshot", "serverTimeMs"), firstEvent.keys)
            }
            if (step.containsKey("open_2")) {
                second = PushWatch(background, secondNotifier)
                expect("第二条流首条应是整份", setOf("snapshot", "serverTimeMs"), step.getValue("events_2").jsonArray.first().jsonObject.keys)
            }

            val events = step.getValue("events_b64").jsonArray.map { PushEvent.parseFrom(bytes(it)) }
            expect("事件的两种写法条数一致", step.getValue("events").jsonArray.size, events.size)
            events.forEach { event ->
                kinds += event.kindCase.name
                event.pushes().forEach(first::receive)
            }
            val events2 = step.getValue("events_2_b64").jsonArray.map { PushEvent.parseFrom(bytes(it)) }
            expect("第二条流事件的两种写法条数一致", step.getValue("events_2").jsonArray.size, events2.size)
            events2.forEach { event -> event.pushes().forEach { second?.receive(it) } }

            val seen = step.getValue("after").jsonObject.getValue("seen").jsonArray.map { it.jsonPrimitive.content }
            expect("第一台手机记得的", seen, firstNotifier.shown)
            if (second != null) expect("第二台手机记得的", seen, secondNotifier.shown)

            if (step.containsKey("stream_ended")) {
                val end = step.getValue("stream_ended").jsonObject
                expect("收尾的状态码", "UNAVAILABLE", end.getValue("code").jsonPrimitive.content)
                expect("收尾的原因", "stream_cancelled", end.getValue("reason").jsonPrimitive.content)
            }
            if (step.containsKey("stream_ended_2")) {
                val end = step.getValue("stream_ended_2").jsonObject
                expect("第二条流收尾的状态码", "UNAVAILABLE", end.getValue("code").jsonPrimitive.content)
            }
        }
        // 整份与新推的两种都走到了
        assertEquals(setOf("SNAPSHOT", "POSTED"), kinds)
    }
}
