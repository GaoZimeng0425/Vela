package com.gaozimeng.vela.android.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 配对码的样例:与 Mac 端 `PairPayloadTests.swift` 各持同一份字面量,改格式 = 两端的测试在同一个提交里一起变。
 * 自 herdr 的 PairPayloadTests 搬来,端口换成 Vela 的 7791。
 */
class PairPayloadTest {
    private val golden =
        """{"host":"100.119.43.15","name":"测试的 Mac","port":7791,"token":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","v":1}"""

    /** 带全部地址的配对码:`hosts` 按优先级,第一个就是 `host:port` */
    private val goldenWithHosts =
        """{"host":"192.168.56.114","hosts":["192.168.56.114:7791","172.28.96.235:7791"],"name":"测试的 Mac","port":7791,"token":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","v":1}"""

    private val token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    /** `hosts` 里的空白项跳过;全是空白就只剩 `host:port`(2026-12-21 真机上存下过一份地址全是空串的配对) */
    @Test
    fun blankAddressesAreSkipped() {
        val allBlank = """{"host":"192.168.56.114","hosts":["", " "],"port":7791,"token":"$token","v":1}"""
        assertEquals(PairParseOutcome.Ok(Pairing(token, listOf("192.168.56.114:7791"))), parsePairPayload(allBlank))

        val partlyBlank = """{"host":"192.168.56.114","hosts":["", "172.28.96.235:7791"],"port":7791,"token":"$token","v":1}"""
        assertEquals(PairParseOutcome.Ok(Pairing(token, listOf("172.28.96.235:7791"))), parsePairPayload(partlyBlank))
    }

    /** 诊断用的描述只说结构,不带字串的原值(原码里有令牌);数字也只说几位 */
    @Test
    fun theDescriptionNeverCarriesTheValues() {
        val described = describePairCode(goldenWithHosts)

        assertFalse(described.contains(token))
        assertFalse(described.contains("192.168.56.114"))
        assertFalse(described.contains("测试的 Mac"))
        assertFalse(described.contains("7791"))
        assertTrue(described, described.contains("hosts:数组 2 项(19 字符/18 字符)"))
        assertTrue(described, described.contains("port:数 4 位"))

        val numeric = describePairCode("""{"v":1,"secret":123456,"items":[12,"ab"]}""")

        assertEquals("JSON 的键:v:数 1 位, secret:数 6 位, items:数组 2 项(2 位/2 字符)", numeric)
    }

    /** 不是配对码的东西也说得出个样子 */
    @Test
    fun theDescriptionCoversThingsThatAreNotPairCodes() {
        assertEquals("不是 JSON,5 个字符", describePairCode("hello"))
        assertEquals("JSON 但不是对象(JsonArray)", describePairCode("[1,2]"))
    }

    @Test
    fun decodesTheGoldenPairCode() {
        val outcome = parsePairPayload(golden)

        assertEquals(
            PairParseOutcome.Ok(Pairing(token, listOf("100.119.43.15:7791"), "测试的 Mac")),
            outcome,
        )
    }

    @Test
    fun decodesEveryAddressInPriorityOrder() {
        val outcome = parsePairPayload(goldenWithHosts)

        assertEquals(
            PairParseOutcome.Ok(
                Pairing(
                    token,
                    listOf("192.168.56.114:7791", "172.28.96.235:7791"),
                    "测试的 Mac",
                ),
            ),
            outcome,
        )
    }

    @Test
    fun skipsKeysItDoesNotKnow() {
        val newer = """{"v":1,"host":"192.168.1.5","port":7791,"token":"ab","something_new":true}"""

        assertEquals(PairParseOutcome.Ok(Pairing("ab", listOf("192.168.1.5:7791"))), parsePairPayload(newer))
    }

    @Test
    fun tellsTheThreeOutcomesApart() {
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload("hello"))
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(""))
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload("[1,2,3]"))

        val newerVersion = """{"v":2,"host":"192.168.1.5","port":7791,"token":"ab"}"""
        assertEquals(PairParseOutcome.NewerVersion, parsePairPayload(newerVersion))
    }

    @Test
    fun aMissingOrEmptyFieldIsNotAPairCode() {
        val missingToken = """{"v":1,"host":"192.168.1.5","port":7791}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(missingToken))

        val missingVersion = """{"host":"192.168.1.5","port":7791,"token":"ab"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(missingVersion))

        val emptyToken = """{"v":1,"host":"192.168.1.5","port":7791,"token":""}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(emptyToken))

        val noPort = """{"v":1,"host":"192.168.1.5","port":0,"token":"ab"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(noPort))

        val noHost = """{"v":1,"host":"","port":7791,"token":"ab"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(noHost))
    }

    @Test
    fun aWronglyTypedFieldIsNotAPairCode() {
        // 与 Mac 端一致:类型不对就是解不开。kotlinx.serialization 默认连带引号的数字都收,这里钉住它不松
        val portIsText = """{"v":1,"host":"192.168.1.5","port":"7791","token":"ab"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(portIsText))

        val versionIsText = """{"v":"2","host":"192.168.1.5","port":7791,"token":"ab"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(versionIsText))

        val hostIsNumber = """{"v":1,"host":192168105,"port":7791,"token":"ab"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(hostIsNumber))

        val nameIsNumber = """{"v":1,"host":"192.168.1.5","port":7791,"token":"ab","name":7}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(nameIsNumber))

        val hostsIsText = """{"v":1,"host":"192.168.1.5","port":7791,"token":"ab","hosts":"192.168.1.5:7791"}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(hostsIsText))

        val hostsHasANumber = """{"v":1,"host":"192.168.1.5","port":7791,"token":"ab","hosts":[192168105]}"""
        assertEquals(PairParseOutcome.NotPairCode, parsePairPayload(hostsHasANumber))
    }

    @Test
    fun aNullMachineNameOrAddressListMeansAbsent() {
        val nullName = """{"v":1,"host":"192.168.1.5","port":7791,"token":"ab","name":null,"hosts":null}"""

        assertEquals(PairParseOutcome.Ok(Pairing("ab", listOf("192.168.1.5:7791"))), parsePairPayload(nullName))
    }

    @Test
    fun anEmptyAddressListFallsBackToTheSingleAddress() {
        val payload = PairPayload(1, "192.168.1.5", 7791, "ab", hosts = emptyList())

        assertEquals(listOf("192.168.1.5:7791"), payload.addresses)
        assertNull(payload.name)
    }

    @Test
    fun splitsAnAddressIntoHostAndPort() {
        assertEquals(Target("192.168.1.5", 7791), splitTarget("192.168.1.5:7791"))
        assertEquals(Target("[fd7a::1]", 7791), splitTarget("[fd7a::1]:7791"))
        assertEquals(Target("fd7a::1", 7791), splitTarget("fd7a::1:7791"))
        assertEquals(Target("mac.local", 7791), splitTarget("mac.local:7791"))

        assertNull(splitTarget("192.168.1.5"))
        assertNull(splitTarget("192.168.1.5:"))
        assertNull(splitTarget(":7791"))
        assertNull(splitTarget("192.168.1.5:http"))
        assertNull(splitTarget("192.168.1.5:99999"))
    }
}
