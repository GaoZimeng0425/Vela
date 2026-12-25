package com.gaozimeng.vela.android

import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.ui.nav.PageMotion
import com.gaozimeng.vela.android.ui.nav.StackedPage

/**
 * 从「现在该显示哪一页」([AppViewModel.page])推出「这一页底下还压着哪几页」。
 *
 * 视图模型只说最上面是哪一页;换页的动效要知道底下是谁、返回该回哪儿,所以在这里记一条走过来的路(只记每页的键,
 * 存得进 rememberSaveable,转屏也在)。规矩:对话页总在最底下;走到一页已经在路上的,就退回那一页;否则叠上去。
 * 于是从一件任务的详情点进它的上级、下级,返回是一件一件退回来,不是一下子回到看板。
 */

/** 「会话」页:以前的对话,从对话页右上角的菜单进。视图模型不管它的开合,由 [VelaApp] 自己记 */
data class ConversationsPage(val pairing: Pairing) : Page

/** 走过来的路,记在组合里;[goTo] 走到一页,返回之后的路 */
internal class PageTrail(private var keys: List<String> = emptyList()) {
    fun goTo(
        page: Page,
        paired: Boolean,
    ): List<String> = nextTrail(keys, page, paired).also { keys = it }

    companion object {
        val Saver: Saver<PageTrail, Any> = listSaver(save = { it.keys }, restore = { PageTrail(it) })
    }
}

private const val KEY_LOADING = "loading"
private const val KEY_START = "start"
private const val KEY_CHAT = "chat"
private const val KEY_SCAN = "scan"
private const val KEY_STATUS = "status"
private const val KEY_BOARD = "board"
private const val KEY_CONVERSATIONS = "conversations"
private const val KEY_TASK_PREFIX = "task:"

/** 一页的键:同一个键就是同一页(任务详情一件一页) */
internal val Page.trailKey: String
    get() =
        when (this) {
            Page.Loading -> KEY_LOADING
            Page.Start -> KEY_START
            Page.Scan -> KEY_SCAN
            is Page.Chat -> KEY_CHAT
            is Page.Status -> KEY_STATUS
            is Page.Board -> KEY_BOARD
            is Page.TaskDetail -> KEY_TASK_PREFIX + taskId
            is ConversationsPage -> KEY_CONVERSATIONS
        }

/** 走到 [page] 之后的路 */
internal fun nextTrail(
    trail: List<String>,
    page: Page,
    paired: Boolean,
): List<String> {
    val key = page.trailKey
    if (page is Page.Loading || page is Page.Start || page is Page.Chat) return listOf(key)
    val base = if (paired) KEY_CHAT else KEY_START
    val under = if (trail.firstOrNull() == base) trail else listOf(base)
    val at = under.indexOf(key)
    return if (at >= 0) under.take(at + 1) else under + key
}

/** 最上面这页底下是不是另一件任务的详情;是就给出它的任务号,返回时退到它 */
internal fun taskBeneath(trail: List<String>): String? =
    trail.getOrNull(trail.size - 2)?.takeIf { it.startsWith(KEY_TASK_PREFIX) }?.removePrefix(KEY_TASK_PREFIX)

/** 路上的每一页连同它怎么进来;最上面那页就用 [page] 本身,底下的按键还原 */
internal fun stackOf(
    trail: List<String>,
    page: Page,
    pairing: Pairing?,
): List<StackedPage<Page>> =
    trail.mapNotNull { key ->
        val each = if (key == page.trailKey) page else pageFor(key, pairing)
        each?.let { StackedPage(key, it.motion, it) }
    }

private val Page.motion: PageMotion
    get() =
        when (this) {
            Page.Loading, Page.Start, is Page.Chat -> PageMotion.Base
            Page.Scan -> PageMotion.Fade
            is Page.Status, is Page.Board, is Page.TaskDetail, is ConversationsPage -> PageMotion.Slide
        }

private fun pageFor(
    key: String,
    pairing: Pairing?,
): Page? =
    when {
        key == KEY_LOADING -> Page.Loading
        key == KEY_START -> Page.Start
        key == KEY_SCAN -> Page.Scan
        pairing == null -> null
        key == KEY_CHAT -> Page.Chat(pairing)
        key == KEY_STATUS -> Page.Status(pairing)
        key == KEY_BOARD -> Page.Board(pairing)
        key == KEY_CONVERSATIONS -> ConversationsPage(pairing)
        key.startsWith(KEY_TASK_PREFIX) -> Page.TaskDetail(pairing, key.removePrefix(KEY_TASK_PREFIX))
        else -> null
    }
