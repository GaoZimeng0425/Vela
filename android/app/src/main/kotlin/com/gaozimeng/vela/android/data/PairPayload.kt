package com.gaozimeng.vela.android.data

import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.intOrNull

/** 配对码原文的格式(ADR-0036 第 2.1 节):一行 JSON,Mac 的「手机」页出成二维码,手机扫码得到的就是它。 */
@Serializable
data class PairPayload(
    /** 格式版本,现在是 1 */
    val v: Int,
    val host: String,
    val port: Int,
    val token: String,
    /** 机器名,只用来显示 */
    val name: String? = null,
    /**
     * 这台 Mac 全部能连的地址 `host:port`,按优先级;第一个就是 `host:port`。
     * 只有一个地址时 Mac 不写这一项。旧 app 不认得它,只用 `host`
     */
    val hosts: List<String>? = null,
) {
    /** 手机挨个试的地址 */
    val addresses: List<String>
        get() = hosts?.takeIf { it.isNotEmpty() } ?: listOf("$host:$port")

    companion object {
        const val VERSION = 1
    }
}

/** 扫到一串东西之后的结果 */
sealed interface PairParseOutcome {
    /** 是配对码 */
    data class Ok(val pairing: Pairing) : PairParseOutcome

    /** 是配对码,但版本比这个 app 新:先升级手机上的 Vela */
    data object NewerVersion : PairParseOutcome

    /** 不是配对码(扫到了别的码) */
    data object NotPairCode : PairParseOutcome
}

private val json = Json { ignoreUnknownKeys = true }

/**
 * 解析配对码:不认识的键跳过,老 app 扫得到新码。解不开、缺字段、类型不对、令牌是空的都算「不是配对码」。
 * 与 Mac 端 `parsePairPayload` 同一套判定,两端共用同一份样例(见 PairPayloadTest 与 PairPayloadTests.swift)
 */
fun parsePairPayload(text: String): PairParseOutcome {
    val root =
        try {
            json.parseToJsonElement(text)
        } catch (_: SerializationException) {
            return PairParseOutcome.NotPairCode
        }
    if (!hasThePairCodeShape(root)) return PairParseOutcome.NotPairCode
    val payload =
        try {
            json.decodeFromJsonElement(PairPayload.serializer(), root)
        } catch (_: SerializationException) {
            return PairParseOutcome.NotPairCode
        }
    if (payload.v != PairPayload.VERSION) return PairParseOutcome.NewerVersion
    if (payload.host.isEmpty() || payload.port <= 0 || payload.token.isEmpty()) {
        return PairParseOutcome.NotPairCode
    }
    return PairParseOutcome.Ok(Pairing(payload.token, payload.addresses, payload.name))
}

/**
 * 各键的类型对不对:`v` / `port` 是不带引号的整数,`host` / `token` / `name` 是字串,`hosts` 是字串的数组。
 * 这一步不能省:kotlinx.serialization 读整数时把带引号的数字也收下,Mac 端的系统解码器却不收,两端要判得一样
 */
private fun hasThePairCodeShape(root: JsonElement): Boolean {
    val obj = root as? JsonObject ?: return false
    fun number(key: String): Boolean = obj[key]?.let { it is JsonPrimitive && !it.isString && it.intOrNull != null } == true
    fun string(key: String): Boolean = obj[key]?.let { it is JsonPrimitive && it.isString } == true
    fun optionalString(key: String): Boolean = obj[key] == null || obj[key] is JsonNull || string(key)
    val hosts = obj["hosts"]
    return number("v") &&
        string("host") &&
        number("port") &&
        string("token") &&
        optionalString("name") &&
        (hosts == null || hosts is JsonNull || (hosts is JsonArray && hosts.all { it is JsonPrimitive && it.isString }))
}
