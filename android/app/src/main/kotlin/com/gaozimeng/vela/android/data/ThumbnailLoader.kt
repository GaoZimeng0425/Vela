package com.gaozimeng.vela.android.data

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap

/** 向 Mac 要一张缩略图的结局 */
sealed interface ThumbnailFetch {
    class Got(val jpeg: ByteArray) : ThumbnailFetch

    /** 这张出不了,再要也一样 */
    data object Gone : ThumbnailFetch

    /** 这会儿要不到(没连着、超时、太忙),以后再要 */
    data object Unavailable : ThumbnailFetch
}

/** 界面拿到的 */
sealed interface Thumbnail {
    data class Image(val bitmap: Bitmap) : Thumbnail

    data object Gone : Thumbnail

    data object Later : Thumbnail
}

/**
 * 缩略图:内存里一份解好的,缓存目录里一份原样的,都没有才去 Mac 取([fetch])。同一张同时只取一次,
 * 全机同时最多取 [PARALLEL] 张;要它的协程取消了(滑出屏外),在途的调用跟着取消。
 * [online] 是连接的会话:换了就值得把没取到的再要一次。换 Mac、解除配对时 [clear]。
 */
class ThumbnailLoader(
    private val fetch: suspend (id: String, edge: Int) -> ThumbnailFetch,
    private val cache: ThumbnailCache,
    val online: StateFlow<Any?>,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    private val memory =
        object : LruCache<String, Bitmap>(memoryBytes()) {
            override fun sizeOf(
                key: String,
                value: Bitmap,
            ): Int = value.allocationByteCount
        }
    private val gone: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val locks = ConcurrentHashMap<String, Mutex>()
    private val permits = Semaphore(PARALLEL)

    /** 清一次加一:清之前发出去、清之后才回来的那张不能再存下 */
    @Volatile
    private var era = 0

    /** 内存里现成的,组合里直接拿,滚回来不闪 */
    fun cached(
        id: String,
        edge: Int,
    ): Bitmap? = memory.get(key(id, edge))

    suspend fun load(
        id: String,
        edge: Int,
    ): Thumbnail {
        val key = key(id, edge)
        return locks.getOrPut(key) { Mutex() }.withLock {
            memory.get(key)?.let { Thumbnail.Image(it) }
                ?: if (key in gone) Thumbnail.Gone else fromDisk(key, edge) ?: fromMac(id, edge, key)
        }
    }

    suspend fun clear() {
        synchronized(this) {
            era += 1
            memory.evictAll()
            gone.clear()
        }
        withContext(io) { cache.clear() }
    }

    private suspend fun fromDisk(
        key: String,
        edge: Int,
    ): Thumbnail? {
        val started = era
        val bitmap = withContext(io) { cache.read(key)?.let { decode(it, edge) } } ?: return null
        return keep(started, key, bitmap)
    }

    private suspend fun fromMac(
        id: String,
        edge: Int,
        key: String,
    ): Thumbnail {
        val started = era
        return when (val got = permits.withPermit { fetch(id, edge) }) {
            is ThumbnailFetch.Got -> {
                val bitmap = withContext(io) { decode(got.jpeg, edge) }
                if (bitmap == null) {
                    missing(key)
                } else {
                    withContext(io) { synchronized(this@ThumbnailLoader) { if (started == era) cache.write(key, got.jpeg) } }
                    keep(started, key, bitmap)
                }
            }

            ThumbnailFetch.Gone -> missing(key)

            ThumbnailFetch.Unavailable -> Thumbnail.Later
        }
    }

    private fun missing(key: String): Thumbnail {
        gone += key
        return Thumbnail.Gone
    }

    private fun keep(
        started: Int,
        key: String,
        bitmap: Bitmap,
    ): Thumbnail {
        synchronized(this) { if (started == era) memory.put(key, bitmap) }
        return Thumbnail.Image(bitmap)
    }

    private fun key(
        id: String,
        edge: Int,
    ) = "$edge:$id"

    /** 只解到最长边不超过 [edge]:先读尺寸,再按倍数缩着解;解不开的回 null */
    private fun decode(
        jpeg: ByteArray,
        edge: Int,
    ): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
        val longest = maxOf(bounds.outWidth, bounds.outHeight)
        if (longest <= 0) return null
        var sample = 1
        while (longest / sample > edge) sample *= 2
        return BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, BitmapFactory.Options().apply { inSampleSize = sample })
    }

    private companion object {
        const val PARALLEL = 3

        /** 内存里最多占堆的八分之一,封顶 32 MiB */
        fun memoryBytes(): Int = minOf(Runtime.getRuntime().maxMemory() / 8, 32L * 1024 * 1024).toInt()
    }
}
