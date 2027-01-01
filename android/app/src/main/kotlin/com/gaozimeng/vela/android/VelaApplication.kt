package com.gaozimeng.vela.android

import android.app.Application
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.datastore.preferences.preferencesDataStore
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.attach.AttachmentFiles
import com.gaozimeng.vela.android.attach.GrpcAttachmentUploader
import com.gaozimeng.vela.android.attach.describeUri
import com.gaozimeng.vela.android.attach.discardCapture
import com.gaozimeng.vela.android.attach.sweepCaptures
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ChatNotice
import com.gaozimeng.vela.android.chat.Outbox
import com.gaozimeng.vela.android.chat.encodeOutbox
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.data.ArchiveKeeper
import com.gaozimeng.vela.android.data.LocalArchive
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.data.PreferencesPairingStore
import com.gaozimeng.vela.android.data.RememberedRevision
import com.gaozimeng.vela.android.data.ThumbnailCache
import com.gaozimeng.vela.android.data.ThumbnailLoader
import com.gaozimeng.vela.android.net.AttachmentClient
import com.gaozimeng.vela.android.net.CommandClient
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.net.ThumbnailClient
import com.gaozimeng.vela.android.net.defaultNetworkChanges
import com.gaozimeng.vela.android.questions.QuestionCenter
import com.gaozimeng.vela.android.service.ApprovalWatchService
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

private val Context.dataStore by preferencesDataStore(name = "vela")

/** 应用级的几样单例:配对存在哪、到 Mac 的连接、对话流与对话页的状态、任务看板、放行中心、一个比页面活得久的协程作用域 */
class VelaApplication : Application() {
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    val pairingStore: PairingStore by lazy { PreferencesPairingStore(applicationContext.dataStore) }

    val link: RemoteLink by lazy {
        GrpcRemoteLink(
            scope = appScope,
            onAddressProven = { pairingStore.rememberHost(it) },
            networkChanges = defaultNetworkChanges(this),
        )
    }

    /** 手机上存的那一份:上次的对话、任务卡、还没送到的话 */
    private val archive by lazy { LocalArchive(File(filesDir, "archive")) }

    private val conversationStream by lazy { ConversationStream(appScope, link) }

    private val taskStream by lazy { TaskStream(appScope, link) }

    private val attachmentFiles by lazy {
        AttachmentFiles(File(filesDir, "outgoing"), open = { contentResolver.openInputStream(it) })
    }

    private val rememberedRevision by lazy { RememberedRevision(appScope, archive, pairingStore.pairing, link.state) }

    /** 附件:输入框上的草稿与发件箱要传的都走它 */
    val attachments: GrpcAttachmentUploader by lazy {
        GrpcAttachmentUploader(
            scope = appScope,
            files = attachmentFiles,
            client = AttachmentClient(link.session, macRevision = { (link.state.value as? LinkState.Connected)?.version?.contractRevision }),
            describe = { describeUri(this, it) },
            macRevision = rememberedRevision.revision,
            dispose = { discardCapture(this, it) },
        )
    }

    /** 这次打开应用的时刻:比它早、又没人要的附件拷贝是上次留下的 */
    private val startedAt = System.currentTimeMillis()

    private val outbox by lazy {
        Outbox(
            scope = appScope,
            live = conversationStream.live,
            deliver = { item, mac ->
                val ids = item.attachments.map { it.attachmentId }
                conversationStream.send(item.text, item.requestId, mac.token, once = item.onlyOnce, attachmentIds = ids)
            },
            files = attachments,
            save = { pairing, saved -> archive.write(LocalArchive.Slot.Outbox, pairing.archiveId, encodeOutbox(saved)) },
        )
    }

    /** 对话流跟着连接的会话走(会话来了开流,会话没了收尾);对话页要的东西在 ChatModel 上 */
    val chat: ChatModel by lazy { ChatModel(appScope, conversationStream, outbox) }

    /** 任务流同一条会话上开(连接开着就跟着走);看板页要的东西在 TaskBoardModel 上 */
    val taskBoard: TaskBoardModel by lazy { TaskBoardModel(appScope, taskStream) }

    /**
     * 命令(/ 与 $ 的弹窗、权限档、思考强度)。结果的话(/compact 回的那句、错误的人话)
     * 经 onNotice 进对话页现成的末尾提示行;/new、/resume、/reload 的提示不在这里说,
     * 它们在 Mac 上是提示行进消息列表的,经对话流自己来
     */
    val commands: CommandModel by lazy {
        CommandModel(appScope, CommandClient(link), onNotice = { notice: ChatNotice -> chat.showNotice(notice) })
    }

    /** 消息里图片附件的缩略图:缓存目录里存一份,换 Mac、解除配对时删 */
    val thumbnails: ThumbnailLoader by lazy {
        ThumbnailLoader(ThumbnailClient(link)::fetch, ThumbnailCache(File(cacheDir, "thumbnails")), online = link.session)
    }

    /** 放行中心:放行流只有一条(前台服务那条),前台界面读这里的状态、经这里回答 */
    val approvals: ApprovalCenter by lazy { ApprovalCenter(appScope) }

    /** 提问中心(ADR-0070):做法同放行中心,流也在前台服务那条连接上 */
    val questions: QuestionCenter by lazy { QuestionCenter(appScope) }

    /** App 在不在前台:放行通知看它(前台不弹通知,卡在眼前);对话页与放行服务共用 */
    val foreground = MutableStateFlow(false)

    /** 该不该守着放行:配对着、又没点「断开」 */
    private val watching = MutableStateFlow(false)

    override fun onCreate() {
        super.onCreate()
        ArchiveKeeper(
            scope = appScope,
            archive = archive,
            pairing = pairingStore.pairing,
            conversation = conversationStream,
            tasks = taskStream,
            outbox = outbox,
            onLeaveMac = {
                chat.dismissNotice()
                taskBoard.forget()
                commands.forget()
                attachments.forget()
                appScope.launch { thumbnails.clear() }
            },
            onSettled = { queued ->
                withContext(Dispatchers.IO) {
                    attachmentFiles.sweep(queued, before = startedAt)
                    sweepCaptures(this@VelaApplication, startedAt)
                }
            },
        ).start()
        rememberedRevision.start()
        // 解除配对时上面那条不一定走到(应用是带着没有配对的状态起来的):这里再守一道
        appScope.launch {
            pairingStore.pairing.collect { if (it == null) thumbnails.clear() }
        }
        // 配对过了起放行的前台服务,解除配对或点了「断开」才停;服务的连接与流都归服务自己管
        appScope.launch {
            pairingStore.pairing
                .map { it != null && !it.paused }
                .distinctUntilChanged()
                .collect { wanted ->
                    watching.value = wanted
                    val intent = Intent(this@VelaApplication, ApprovalWatchService::class.java)
                    if (wanted) {
                        startApprovals()
                    } else {
                        Log.i(APPROVAL_TAG, "停放行服务")
                        stopService(intent)
                    }
                }
        }
    }

    /** 起放行服务;App 在后台时系统不让起前台服务,拒了就先收着,回前台时再试([pulseApprovals]) */
    fun startApprovals() {
        val intent = Intent(this, ApprovalWatchService::class.java)
        try {
            Log.i(APPROVAL_TAG, "起放行服务")
            startForegroundService(intent)
        } catch (e: Exception) {
            Log.w(APPROVAL_TAG, "放行服务没起来(后台启动限制?):${e.javaClass.simpleName}")
        }
    }

    /** 回到前台时补一次:后台起服务被拒过的话,这里把它补上 */
    fun pulseApprovals() {
        if (watching.value) startApprovals()
    }

    private companion object {
        const val APPROVAL_TAG = "VelaApproval"
    }
}
