package com.gaozimeng.vela.android.data

import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.MutablePreferences
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map
import java.io.IOException

/** 配对存下来的东西:配对令牌、这台 Mac 全部能连的地址、机器名 */
data class Pairing(
    /** 配对令牌:64 位十六进制,每次调用都带着 */
    val token: String,
    /** 这台 Mac 全部能连的地址 `host:port`,按优先级;上次连上的排在最前。至少一个 */
    val hosts: List<String>,
    /** 机器名,只用来显示 */
    val macName: String? = null,
    /** 用户点了「断开」:配对留着,但不连、不守放行,直到点「连上」。重开应用、重启手机都还断着 */
    val paused: Boolean = false,
    /**
     * 手机上存着的那份(上次的对话、没送到的话)记在哪个名下。同一台 Mac 换了令牌、重新扫码之后不变,
     * 由 [PairingStore.save] 定;刚扫出来、还没存过的先按令牌算
     */
    val archiveId: String = archiveOwner(token),
)

/**
 * 重新扫的这份与原来的是不是同一台 Mac(它换过令牌)。机器名相同、又至少有一个地址相同才算:
 * 机器名会撞(出厂都叫「MacBook Pro」),只凭它会把上一台的对话露给另一台。认不准就当另一台
 */
fun isSameMac(
    old: Pairing,
    new: Pairing,
): Boolean = old.token == new.token || (old.macName != null && old.macName == new.macName && old.hosts.any { it in new.hosts })

/** 一个地址的两半 */
data class Target(val host: String, val port: Int)

/** `host:port` 拆成两半;拆不开(没有端口、端口不是 1–65535 的数)是 nil */
fun splitTarget(address: String): Target? {
    val colon = address.lastIndexOf(':')
    if (colon <= 0 || colon == address.length - 1) return null
    val port = address.substring(colon + 1).toIntOrNull() ?: return null
    if (port !in 1..65535) return null
    return Target(address.substring(0, colon), port)
}

/** 配对存在哪:手机上的应用私有目录。换配对、解除配对都从这里走 */
interface PairingStore {
    /** 现在的配对;没配对是 null */
    val pairing: Flow<Pairing?>

    /**
     * 扫码之后存下来,覆盖原来的;还是同一台 Mac([isSameMac])就接着用原来的 [Pairing.archiveId]。
     * 写不进盘(空间满了、文件坏了)返回 false,原来存的不动
     */
    suspend fun save(pairing: Pairing): Boolean

    /** 解除配对。删不掉返回 false,配对还在 */
    suspend fun clear(): Boolean

    /** 断开(true)与连上(false)。写不进盘返回 false,原来是什么还是什么 */
    suspend fun setPaused(paused: Boolean): Boolean

    /** 记下这个地址连上过:下次它排第一。记不住就算了 */
    suspend fun rememberHost(address: String)
}

private val tokenKey = stringPreferencesKey("token")
private val hostsKey = stringPreferencesKey("hosts")
private val nameKey = stringPreferencesKey("name")
private val pausedKey = booleanPreferencesKey("paused")
private val archiveKey = stringPreferencesKey("archive")

/** 地址清单在 Preferences 里的存法:一行一个(地址里没有换行) */
fun encodeAddresses(addresses: List<String>): String = addresses.joinToString("\n")

fun decodeAddresses(text: String): List<String> =
    text.lines().map { it.trim() }.filter { it.isNotEmpty() }.distinct()

/** 把 `address` 挪到最前,其余保持原顺序 */
fun prioritize(addresses: List<String>, address: String): List<String> =
    if (addresses.firstOrNull() == address) {
        addresses
    } else {
        listOf(address) + addresses.filter { it != address }
    }

/** Preferences 里的几项翻译成配对;没配对(没有令牌或没有地址)是 null */
fun Preferences.toPairing(): Pairing? {
    val token = this[tokenKey]?.trim().orEmpty()
    val hosts = decodeAddresses(this[hostsKey].orEmpty())
    if (token.isEmpty() || hosts.isEmpty()) return null
    return Pairing(
        token = token,
        hosts = hosts,
        macName = this[nameKey]?.trim()?.takeIf { it.isNotEmpty() },
        paused = this[pausedKey] == true,
        archiveId = this[archiveKey] ?: archiveOwner(token),
    )
}

/** 配对存在 DataStore Preferences 里(自 herdr 的 BridgePrefs.kt 搬来):应用私有目录、不允许系统备份,不另加密 */
class PreferencesPairingStore(private val prefs: DataStore<Preferences>) : PairingStore {
    override val pairing: Flow<Pairing?> = prefs.data.map { it.toPairing() }

    override suspend fun save(pairing: Pairing): Boolean =
        write {
            val old = it.toPairing()
            it[archiveKey] = if (old != null && isSameMac(old, pairing)) old.archiveId else archiveOwner(pairing.token)
            it[tokenKey] = pairing.token
            it[hostsKey] = encodeAddresses(pairing.hosts)
            if (pairing.macName == null) it.remove(nameKey) else it[nameKey] = pairing.macName
            // 扫了码就是要连:上一份配对断开着的话,不带过来
            if (pairing.paused) it[pausedKey] = true else it.remove(pausedKey)
        }

    override suspend fun clear(): Boolean =
        write {
            it.remove(tokenKey)
            it.remove(hostsKey)
            it.remove(nameKey)
            it.remove(pausedKey)
            it.remove(archiveKey)
        }

    override suspend fun setPaused(paused: Boolean): Boolean =
        write { if (paused) it[pausedKey] = true else it.remove(pausedKey) }

    override suspend fun rememberHost(address: String) {
        try {
            prefs.edit {
                val hosts = decodeAddresses(it[hostsKey].orEmpty())
                if (hosts.size > 1) it[hostsKey] = encodeAddresses(prioritize(hosts, address))
            }
        } catch (_: IOException) {
            // 记不住就算了:下次照原来的顺序试
        }
    }

    /** 写一回;盘写不进去(空间满了、文件坏了)不往上抛,只告诉调用方没写成 */
    private suspend fun write(change: (MutablePreferences) -> Unit): Boolean =
        try {
            prefs.edit(change)
            true
        } catch (_: IOException) {
            false
        }
}
