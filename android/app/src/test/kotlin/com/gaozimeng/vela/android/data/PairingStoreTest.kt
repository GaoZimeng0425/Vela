package com.gaozimeng.vela.android.data

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class PairingStoreTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private lateinit var scope: CoroutineScope
    private lateinit var store: PairingStore

    @Before
    fun setUp() {
        scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
        val prefs =
            PreferenceDataStoreFactory.create(scope = scope) {
                File(tmp.root, "pairing.preferences_pb")
            }
        store = PreferencesPairingStore(prefs)
    }

    @After
    fun tearDown() {
        scope.cancel()
    }

    @Test
    fun aFreshStoreHasNoPairing() =
        runBlocking {
            assertNull(store.pairing.first())
        }

    @Test
    fun aSavedPairingComesBackTheSame() =
        runBlocking {
            val pairing = Pairing("ab12", listOf("100.1.2.3:7791", "192.168.1.5:7791"), "测试的 Mac")

            store.save(pairing)

            assertEquals(pairing, store.pairing.first())
        }

    @Test
    fun savingWithoutAMachineNameClearsTheOldOne() =
        runBlocking {
            store.save(Pairing("ab12", listOf("100.1.2.3:7791"), "旧名字"))
            store.save(Pairing("cd34", listOf("192.168.1.5:7791")))

            assertEquals(Pairing("cd34", listOf("192.168.1.5:7791")), store.pairing.first())
        }

    @Test
    fun clearingRemovesThePairing() =
        runBlocking {
            store.save(Pairing("ab12", listOf("100.1.2.3:7791"), "测试的 Mac"))

            store.clear()

            assertNull(store.pairing.first())
        }

    /** 断开写在盘上,配对的其余部分不动;重新扫码就是要连,不带着断开 */
    @Test
    fun pausingIsRememberedUntilConnectedOrPairedAgain() =
        runBlocking {
            val pairing = Pairing("ab12", listOf("a:1", "b:2"), "测试的 Mac")
            store.save(pairing)

            assertTrue(store.setPaused(true))
            assertEquals(pairing.copy(paused = true), store.pairing.first())

            assertTrue(store.setPaused(false))
            assertEquals(pairing, store.pairing.first())

            store.setPaused(true)
            store.save(pairing)
            assertEquals(pairing, store.pairing.first())

            store.setPaused(true)
            store.clear()
            store.save(pairing)
            assertEquals(pairing, store.pairing.first())
        }

    /** 换了令牌重新扫:机器名相同、又有地址对得上才算同一台,手机上存着的才接着用 */
    @Test
    fun onlyTheSameMacKeepsWhatIsStoredOnThePhone() =
        runBlocking {
            val home = Pairing("ab12", listOf("100.1.2.3:7791", "192.168.1.5:7791"), "MacBook Pro")

            suspend fun keepsArchive(next: Pairing): Boolean {
                store.clear()
                store.save(home)
                val before = checkNotNull(store.pairing.first()).archiveId
                store.save(next)
                return checkNotNull(store.pairing.first()).archiveId == before
            }

            assertTrue(keepsArchive(Pairing("cd34", listOf("192.168.1.9:7791", "100.1.2.3:7791"), "MacBook Pro")))
            assertTrue("同一枚码再扫一遍", keepsArchive(home.copy(macName = "改过名")))
            assertFalse("只有名字一样", keepsArchive(Pairing("cd34", listOf("100.9.9.9:7791"), "MacBook Pro")))
            assertFalse("只有地址一样", keepsArchive(Pairing("cd34", home.hosts, "别的 Mac")))
            assertFalse("没有名字,认不准", keepsArchive(Pairing("cd34", home.hosts)))
        }

    /** 换过两回令牌也还是那一份;解除配对之后再扫从头来 */
    @Test
    fun theStoredArchiveFollowsTheMacUntilUnpaired() =
        runBlocking {
            store.save(Pairing("t1", listOf("a:1"), "测试的 Mac"))
            store.save(Pairing("t2", listOf("a:1"), "测试的 Mac"))
            store.save(Pairing("t3", listOf("a:1"), "测试的 Mac"))
            assertEquals(archiveOwner("t1"), store.pairing.first()?.archiveId)

            store.clear()
            store.save(Pairing("t4", listOf("a:1"), "测试的 Mac"))
            assertEquals(archiveOwner("t4"), store.pairing.first()?.archiveId)
        }

    @Test
    fun theAddressThatWorkedComesFirstNextTime() =
        runBlocking {
            store.save(Pairing("ab12", listOf("a:1", "b:2", "c:3")))

            store.rememberHost("b:2")

            assertEquals(listOf("b:2", "a:1", "c:3"), store.pairing.first()?.hosts)
        }

    @Test
    fun rememberingAnAddressIsANoOpWithASingleAddress() =
        runBlocking {
            store.save(Pairing("ab12", listOf("a:1")))

            store.rememberHost("a:1")

            assertEquals(listOf("a:1"), store.pairing.first()?.hosts)
        }

    /** 盘写不进去(目录只读):存、删都回 false,不往上抛;原来存的那份不变 */
    @Test
    fun aStoreThatCannotBeWrittenToReportsItInsteadOfThrowing() =
        runBlocking {
            val dir = tmp.newFolder("locked")
            val prefs =
                PreferenceDataStoreFactory.create(scope = scope) {
                    File(dir, "pairing.preferences_pb")
                }
            val store = PreferencesPairingStore(prefs)
            val saved = Pairing("ab12", listOf("a:1", "b:2"), "测试的 Mac")
            assertTrue(store.save(saved))

            dir.setWritable(false)
            try {
                assertFalse(store.save(Pairing("cd34", listOf("c:3"))))
                assertFalse(store.clear())
                store.rememberHost("b:2")
                assertEquals(saved, store.pairing.first())
            } finally {
                dir.setWritable(true)
            }
        }

    @Test
    fun addressListsRoundTripThroughText() {
        val addresses = listOf("100.1.2.3:7791", "192.168.1.5:7791", "[fd7a::1]:7791")

        assertEquals(addresses, decodeAddresses(encodeAddresses(addresses)))
        assertEquals(emptyList<String>(), decodeAddresses(""))
        assertEquals(listOf("a:1", "b:2"), decodeAddresses("\n a:1 \n\nb:2\na:1\n"))
    }

    @Test
    fun prioritizingMovesTheAddressToTheFrontAndKeepsTheRestInOrder() {
        assertEquals(listOf("b", "a", "c"), prioritize(listOf("a", "b", "c"), "b"))
        assertEquals(listOf("a", "b", "c"), prioritize(listOf("a", "b", "c"), "a"))
        assertEquals(listOf("z", "a", "b"), prioritize(listOf("a", "b"), "z"))
    }
}
