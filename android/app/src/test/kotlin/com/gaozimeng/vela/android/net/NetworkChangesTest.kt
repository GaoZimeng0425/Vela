package com.gaozimeng.vela.android.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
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
}
