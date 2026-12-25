package com.gaozimeng.vela.android.data

import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** 没连着时照记住的修订号给入口:重开应用还在,换一台 Mac 不带过去 */
class RememberedRevisionTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val pairing = MutableStateFlow<Pairing?>(Pairing("token", listOf("mac:1"), "家"))
    private val link = MutableStateFlow<LinkState>(LinkState.Unpaired)

    @After
    fun stop() = scope.cancel()

    private fun open() = RememberedRevision(scope, LocalArchive(tmp.root), pairing, link).also { it.start() }

    private suspend fun RememberedRevision.becomes(expected: Int?) {
        withTimeout(5_000) { while (revision.value != expected) delay(10) }
    }

    @Test
    fun itOutlivesTheConnectionAndTheAppButNotTheMac() =
        runBlocking {
            val first = open()
            link.value = LinkState.Connected("mac:1", VersionInfo("1", "1", "v1", 2), 0, 0)
            first.becomes(2)
            link.value = LinkState.Unreachable(1)
            delay(100)
            assertEquals(2, first.revision.value)

            val again = open()
            again.becomes(2)

            pairing.value = Pairing("other", listOf("else:1"), "另一台")
            again.becomes(null)
        }
}
