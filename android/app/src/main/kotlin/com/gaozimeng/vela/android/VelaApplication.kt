package com.gaozimeng.vela.android

import android.app.Application
import android.content.Context
import androidx.datastore.preferences.preferencesDataStore
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.data.PreferencesPairingStore
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.RemoteLink
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

private val Context.dataStore by preferencesDataStore(name = "vela")

/** 应用级的几样单例:配对存在哪、到 Mac 的连接、对话流与对话页的状态、一个比页面活得久的协程作用域 */
class VelaApplication : Application() {
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    val pairingStore: PairingStore by lazy { PreferencesPairingStore(applicationContext.dataStore) }

    val link: RemoteLink by lazy {
        GrpcRemoteLink(scope = appScope, onAddressProven = { pairingStore.rememberHost(it) })
    }

    /** 对话流跟着连接的会话走(会话来了开流,会话没了收尾);对话页要的东西在 ChatModel 上 */
    val chat: ChatModel by lazy { ChatModel(appScope, ConversationStream(appScope, link)) }
}
