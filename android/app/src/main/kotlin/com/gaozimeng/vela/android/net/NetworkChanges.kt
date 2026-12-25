package com.gaozimeng.vela.android.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.util.Log
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.conflate

/**
 * 手机的默认网络每换一次来一声:Wi-Fi 与流量之间切换、断网之后又有了网、VPN(Tailscale)开关。
 * 开着 VPN 时默认网络一直是它那条,底下从 Wi-Fi 换到流量只看得出传输方式变了,也算一次;
 * 信号强弱、测出的网速变了也会来通知,不算。
 * 连接靠它立刻重来([GrpcRemoteLink]),不等下一轮。开始听的那一刻已经在用的网络不算换。
 */
fun defaultNetworkChanges(context: Context): Flow<Unit> =
    callbackFlow {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        var current: Network? = manager.activeNetwork
        var transports: List<Int>? = current?.let(manager::getNetworkCapabilities)?.transports()
        val callback =
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    if (network == current) return
                    current = network
                    transports = null
                    trySend(Unit)
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    capabilities: NetworkCapabilities,
                ) {
                    if (network != current) return
                    val before = transports
                    val after = capabilities.transports()
                    transports = after
                    // 刚换上来的网络紧跟着报一次自己的样子,换的那一声已经来过了
                    if (before != null && before != after) trySend(Unit)
                }

                override fun onLost(network: Network) {
                    if (network != current) return
                    current = null
                    transports = null
                }
            }
        val listening =
            try {
                manager.registerDefaultNetworkCallback(callback)
                true
            } catch (e: RuntimeException) {
                // 系统不让再多听一个(一个应用最多一百个):没有这一声也只是等下一轮重试
                Log.w("VelaLink", "听不到网络变化:${e.javaClass.simpleName}")
                false
            }
        awaitClose { if (listening) manager.unregisterNetworkCallback(callback) }
    }.conflate()

private val TRANSPORTS =
    listOf(
        NetworkCapabilities.TRANSPORT_CELLULAR,
        NetworkCapabilities.TRANSPORT_WIFI,
        NetworkCapabilities.TRANSPORT_BLUETOOTH,
        NetworkCapabilities.TRANSPORT_ETHERNET,
        NetworkCapabilities.TRANSPORT_VPN,
    )

/** 这个网络走的是哪几种传输方式;VPN 会连同底下那一种一起报 */
private fun NetworkCapabilities.transports(): List<Int> = TRANSPORTS.filter(::hasTransport)
