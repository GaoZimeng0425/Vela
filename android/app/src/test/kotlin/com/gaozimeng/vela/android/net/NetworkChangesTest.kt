package com.gaozimeng.vela.android.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowNetwork
import org.robolectric.shadows.ShadowNetworkCapabilities

/** 默认网络换了才来一声:正在用的那个网络、断开本身都不算 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class NetworkChangesTest {
    @Test
    fun onlyADifferentNetworkCounts() =
        runTest(UnconfinedTestDispatcher()) {
            val context: Context = RuntimeEnvironment.getApplication()
            val manager = context.getSystemService(ConnectivityManager::class.java)
            var changes = 0
            val listening = backgroundScope.launch { defaultNetworkChanges(context).collect { changes += 1 } }
            val callback = shadowOf(manager).networkCallbacks.single()
            val wifi = checkNotNull(manager.activeNetwork)
            val cellular: Network = ShadowNetwork.newInstance(4242)

            callback.onAvailable(wifi)
            assertEquals("开始听时就在用的网络不算换", 0, changes)

            callback.onAvailable(cellular)
            assertEquals(1, changes)

            callback.onLost(cellular)
            assertEquals("断开时还没有新网络可用", 1, changes)

            callback.onAvailable(cellular)
            assertEquals("断了又回来要重连", 2, changes)

            listening.cancel()
            assertTrue("不听了就注销", shadowOf(manager).networkCallbacks.isEmpty())
        }

    /** 开着 Tailscale 时默认网络一直是它那条,底下从 Wi-Fi 换到流量只看得出传输方式变了;信号强弱、测出的网速变了不算 */
    @Test
    fun aVpnMovingFromWifiToCellularCountsOnce() =
        runTest(UnconfinedTestDispatcher()) {
            val context: Context = RuntimeEnvironment.getApplication()
            val manager = context.getSystemService(ConnectivityManager::class.java)
            var changes = 0
            backgroundScope.launch { defaultNetworkChanges(context).collect { changes += 1 } }
            val callback = shadowOf(manager).networkCallbacks.single()
            val vpn: Network = ShadowNetwork.newInstance(4242)
            val overWifi = capabilities(NetworkCapabilities.TRANSPORT_VPN, NetworkCapabilities.TRANSPORT_WIFI)

            callback.onAvailable(vpn)
            callback.onCapabilitiesChanged(vpn, overWifi)
            assertEquals("换上来的那一声里已经算过", 1, changes)

            repeat(20) { callback.onCapabilitiesChanged(vpn, capabilities(NetworkCapabilities.TRANSPORT_WIFI, NetworkCapabilities.TRANSPORT_VPN, speed = it)) }
            assertEquals("传输方式没变", 1, changes)

            callback.onCapabilitiesChanged(vpn, capabilities(NetworkCapabilities.TRANSPORT_VPN, NetworkCapabilities.TRANSPORT_CELLULAR))
            assertEquals(2, changes)

            callback.onCapabilitiesChanged(ShadowNetwork.newInstance(7), overWifi)
            assertEquals("不是正在用的那个网络", 2, changes)
        }

    private fun capabilities(
        vararg transports: Int,
        speed: Int = 0,
    ): NetworkCapabilities =
        ShadowNetworkCapabilities.newInstance().also { caps ->
            transports.forEach { shadowOf(caps).addTransportType(it) }
            shadowOf(caps).setLinkDownstreamBandwidthKbps(speed)
        }
}
