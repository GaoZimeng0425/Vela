package com.gaozimeng.vela.android.attach

import android.app.Application
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/** 拍的照片:草稿用不着了就删,启动时只清放了很久的 */
@RunWith(RobolectricTestRunner::class)
class CapturesTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val directory = File(context.cacheDir, "captures")

    private fun taken(uri: Uri) = File(directory, uri.lastPathSegment!!.substringAfterLast('/')).apply { writeText("jpg") }

    @Test
    fun itsOwnPhotoIsDeletedAndNothingElse() {
        val uri = newCapture(context)
        val photo = taken(uri)
        val other = File(context.cacheDir, "other").apply { writeText("o") }

        discardCapture(context, Uri.fromFile(other))
        discardCapture(context, uri)

        assertFalse(photo.exists())
        assertTrue(other.exists())
    }

    @Test
    fun sweepingLeavesRecentPhotosForDraftsNotYetRestored() {
        // 不经 newCapture:FileProvider 把缓存目录记在进程里,Robolectric 每个用例换一个
        directory.mkdirs()
        val old = File(directory, "old.jpg").apply { writeText("o") }.apply { setLastModified(1_000) }
        val recent = File(directory, "recent.jpg").apply { writeText("r") }

        sweepCaptures(context, System.currentTimeMillis())

        assertEquals(false to true, old.exists() to recent.exists())
    }
}
