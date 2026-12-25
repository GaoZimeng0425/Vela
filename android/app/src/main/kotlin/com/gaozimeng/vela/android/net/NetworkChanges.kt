package com.gaozimeng.vela.android.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.util.Log
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.conflate

/**
 * 手机的默认网络每换一次来一声:Wi-Fi 与流量之间切换、断网之后又有了网、VPN(Tailscale)开关。
 * 连接靠它立刻重来([GrpcRemoteLink]),不等下一轮。开始听的那一刻已经在用的网络不算换。
 */
fun defaultNetworkChanges(context: Context): Flow<Unit> =
    callbackFlow {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        var current: Network? = manager.activeNetwork
        val callback =
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    if (network == current) return
                    current = network
                    trySend(Unit)
                }

                override fun onLost(network: Network) {
                    if (network == current) current = null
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
