package com.gaozimeng.vela.android.data

import android.graphics.Bitmap
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.GraphicsMode
import java.io.ByteArrayOutputStream
import java.io.File

/** 缩略图:只取一次、内存与缓存目录各存一份、总量封顶、换 Mac 删干净、解码不超过要的尺寸 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
class ThumbnailLoaderTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val asked = mutableListOf<Pair<String, Int>>()
    private val session = MutableStateFlow<Any?>("first")
    private var answer: suspend (String) -> ThumbnailFetch = { ThumbnailFetch.Got(jpeg(1000, 500)) }

    private fun jpeg(
        width: Int,
        height: Int,
    ): ByteArray =
        ByteArrayOutputStream()
            .also { Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.JPEG, 90, it) }
            .toByteArray()

    private fun loader(cap: Long = 1_000_000) =
        ThumbnailLoader(
            fetch = { id, edge ->
                asked += id to edge
                answer(id)
            },
            cache = ThumbnailCache(File(tmp.root, "thumbs"), cap),
            online = session,
            io = Dispatchers.Unconfined,
        )

    private fun onDisk() = File(tmp.root, "thumbs").listFiles().orEmpty()

    @Test
    fun theSamePictureIsFetchedOnceAndSurvivesARestart() =
        runBlocking {
            val first = loader()
            val mac = CompletableDeferred<ThumbnailFetch>()
            answer = { mac.await() }
            val both = listOf(async { first.load("a", 512) }, async { first.load("a", 512) })
            // 两边都走到等结果那一步再放行
            repeat(5) { yield() }
            mac.complete(ThumbnailFetch.Got(jpeg(1000, 500)))
            both.awaitAll()
            assertTrue(first.cached("a", 512) != null)

            assertTrue(loader().load("a", 512) is Thumbnail.Image)

            assertEquals(listOf("a" to 512), asked)
        }

    @Test
    fun aNewSessionAsksAgainForWhatWasMissing() =
        runBlocking {
            val loader = loader()
            answer = { ThumbnailFetch.Gone }
            loader.load("a", 512)

            session.value = "another"
            answer = { ThumbnailFetch.Got(jpeg(10, 10)) }

            assertTrue(loader.load("a", 512) is Thumbnail.Image)
        }

    @Test
    fun decodingStaysWithinTheAskedEdge() =
        runBlocking {
            val image = loader().load("a", 250) as Thumbnail.Image

            assertTrue("${image.bitmap.width}", image.bitmap.width in 1..250)
        }

    @Test
    fun aMissingPictureIsNotAskedForAgainButAnOfflineOneIs() =
        runBlocking {
            val loader = loader()
            answer = { if (it == "gone") ThumbnailFetch.Gone else ThumbnailFetch.Unavailable }

            repeat(2) { assertEquals(Thumbnail.Gone, loader.load("gone", 512)) }
            repeat(2) { assertEquals(Thumbnail.Later, loader.load("offline", 512)) }

            assertEquals(listOf("gone", "offline", "offline"), asked.map { it.first })
        }

    @Test
    fun bytesThatAreNotAPictureCountAsGone() =
        runBlocking {
            answer = { ThumbnailFetch.Got(byteArrayOf(1, 2, 3)) }

            assertEquals(Thumbnail.Gone, loader().load("a", 512))
            assertEquals(0, onDisk().size)
        }

    @Test
    fun theCacheDirectoryStaysUnderItsCap() =
        runBlocking {
            val one = jpeg(1000, 500).size.toLong()
            val loader = loader(cap = one * 2)

            for (id in listOf("a", "b", "c", "d")) loader.load(id, 512)

            assertTrue(onDisk().sumOf { it.length() } <= one * 2)
            assertTrue(onDisk().isNotEmpty())
        }

    @Test
    fun clearForgetsEverythingIncludingWhatIsStillOnItsWay() =
        runBlocking {
            val loader = loader()
            loader.load("a", 512)
            val late = CompletableDeferred<ThumbnailFetch>()
            answer = { late.await() }
            val pending = async { loader.load("b", 512) }
            yield()

            loader.clear()
            late.complete(ThumbnailFetch.Got(jpeg(10, 10)))
            pending.await()

            assertNull(loader.cached("a", 512))
            assertNull(loader.cached("b", 512))
            assertEquals(0, onDisk().size)
        }

    @Test
    fun leavingTheScreenCancelsTheFetch() =
        runBlocking {
            var cancelled = false
            answer = {
                try {
                    CompletableDeferred<ThumbnailFetch>().await()
                } finally {
                    cancelled = true
                }
            }
            val job = launch { loader().load("a", 512) }
            yield()

            job.cancelAndJoin()

            assertTrue(cancelled)
        }
}
