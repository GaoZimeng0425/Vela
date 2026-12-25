package com.gaozimeng.vela.android.voice

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * 语音听写(ADR-0036 第 3.4 节):照 Mac 对话窗口的做法,识别只往输入框里写,发送才发出。
 * 识别引擎藏在这个接口后面:真实现([SystemDictationEngine])包手机系统的语音识别,
 * 测试与预览给替身。一段按下到识别收尾是一次听写;再按一次追加下一段。
 */
interface DictationEngine {
    /** 开始听;权限没给或引擎起不来回假,[fail] 给一句人话 */
    fun start(listener: DictationListener): Boolean

    /** 说完了:停止收音,已经听到的照样识别完、报上来 */
    fun stop()

    /** 这一次不要了:立刻停,之后什么都不再报 */
    fun cancel()

    /** 这份引擎不要了(离开组合) */
    fun shutdown()
}

/** 听写此刻的状态 */
sealed interface DictationState {
    /** 空闲:按钮是一粒话筒(输入条里没字时实心,有字时白阶底) */
    data object Idle : DictationState

    /** 在听:录音中的底色,声纹条随音量([level] 0..1)跳动 */
    data class Listening(val level: Float) : DictationState
}

/** 引擎往上报的四件事:听到的半截、一段说完的整句、此刻的音量、出错 */
interface DictationListener {
    /** 识别中的半截(还没落定,替换着显示) */
    fun onPartial(text: String)

    /** 一段说完了 */
    fun onFinal(text: String)

    /** 在听时此刻的音量(0..1),声纹条跟着它跳 */
    fun onLevel(level: Float)

    /** 没听成,给一句人话 */
    fun onError(text: String)

    /** 只是这一段没出话(没听清、等太久没人说):按住说话时接着听,别处当没听成 */
    fun onSilence(text: String) = onError(text)

    /** 手机这边识别服务自己没接住(客户端出错、正忙),常见于空的一段;网络、音频、服务端的错不走这里 */
    fun onClientError(text: String) = onError(text)
}

/** 一段识别怎么收的尾 */
sealed interface DictationEnd {
    data object Done : DictationEnd

    /** 这一段没出话 */
    data class Silent(val reason: String) : DictationEnd

    /** [clientSide]:是 [DictationListener.onClientError] 那一类 */
    data class Failed(val reason: String, val clientSide: Boolean = false) : DictationEnd
}

/** 要跟到底的那一方(按住说话,见 [TalkSession]):一段怎么收的、听写被别人停了没有 */
interface DictationObserver {
    /** 一段收尾。回真 = 这件事接手了,控制器不再另报出错 */
    fun ended(end: DictationEnd): Boolean

    /** 被 [DictationController.stop](停收音)或 [DictationController.discard]([discarded],这一次作废)了 */
    fun stopped(discarded: Boolean)
}

/** 没有麦克风权限时给的那一句(按下时系统没给、识别服务报没权限,都是它) */
const val MIC_DENIED_TEXT = "没有麦克风权限,听写用不了。"

/**
 * 听写的控制器:把引擎报的事翻成输入框的整段文字——半截拿「开听时的输入框文字 + 半截」替换着给,
 * 一段收尾把整句接上去。文字怎么拼([composeDictatedText])是纯函数,JVM 测试直接测。
 */
class DictationController(private val engine: DictationEngine) {
    private val _state = MutableStateFlow<DictationState>(DictationState.Idle)
    val state: StateFlow<DictationState> = _state.asStateFlow()

    /** 半截或整段出来时给整段输入框文字(替输入框的 onValueChange 用) */
    var onText: ((String) -> Unit)? = null

    /** 一段没听成时给一句人话(对话页的末尾提示行) */
    var onFailed: ((String) -> Unit)? = null

    var observer: DictationObserver? = null

    /** 停了收音、整句还没到:这时另开一次,上一次的最后一段就丢了 */
    val awaitingResult: Boolean get() = current != null && _state.value !is DictationState.Listening

    /** 在等整句,而这一次还一个字都没写进输入框:现在另开,这一句就什么都不剩 */
    val awaitingWords: Boolean get() = awaitingResult && current?.wrote == false

    /** 还没收尾的那一次听写(在听,或停了收音、整句还没到);收尾、出错、作废之后是 null */
    private var current: Session? = null

    /**
     * 一次听写,从开听到收尾。识别服务收尾慢一拍,上一次的整句与出错可能在下一次开听之后才到:
     * 每次开听各用各的监听者,不是 [current] 的一律不理,不用记「上一次作没作废」。
     * [base] 是开听那一刻输入框里的字,半截与整句都接在它后面。
     */
    private inner class Session(var base: String) : DictationListener {
        /** 往输入框里写过字没有 */
        var wrote = false
            private set

        override fun onPartial(text: String) {
            // 还没听出字就报一段空的:不算写过字,也不拿它清掉已经写进去的
            if (current === this && text.isNotBlank()) write(text)
        }

        override fun onFinal(text: String) {
            if (!finish()) return
            if (text.isNotBlank()) write(text)
            observer?.ended(DictationEnd.Done)
        }

        private fun write(text: String) {
            wrote = true
            onText?.invoke(composeDictatedText(base, text))
        }

        override fun onLevel(level: Float) {
            // 停了收音之后迟到的音量不算:不然按钮又亮回「在听」
            if (current === this && _state.value is DictationState.Listening) _state.value = DictationState.Listening(level)
        }

        override fun onError(text: String) = fail(DictationEnd.Failed(text), text)

        override fun onSilence(text: String) = fail(DictationEnd.Silent(text), text)

        override fun onClientError(text: String) = fail(DictationEnd.Failed(text, clientSide = true), text)

        private fun fail(
            end: DictationEnd,
            text: String,
        ) {
            if (finish() && observer?.ended(end) != true) onFailed?.invoke(text)
        }

        /** 这一次到头了;早就不是当前这一次的回假 */
        private fun finish(): Boolean {
            if (current !== this) return false
            current = null
            _state.value = DictationState.Idle
            return true
        }
    }

    /**
     * 点一下语音按钮:空闲开听(拿当前输入框的文字垫底);在听就停止收音,已经听到的识别完照样接进输入框。
     * 开不起来给一句人话
     */
    fun toggle(currentText: String) {
        if (_state.value is DictationState.Listening) {
            stop()
            return
        }
        val session = Session(currentText)
        current = session
        _state.value = DictationState.Listening(level = 0f)
        if (!engine.start(session) && current === session) {
            current = null
            _state.value = DictationState.Idle
        }
    }

    /** 说完了:停止收音,已经听到的识别完照样接进输入框。没在听就什么都不做 */
    fun stop() {
        observer?.stopped(discarded = false)
        if (_state.value !is DictationState.Listening) return
        _state.value = DictationState.Idle
        engine.stop()
    }

    /**
     * 用户自己改了输入框的字,改完是 [text]。还没写进去过东西的,把垫底的换成改过的,听到的接在后面;
     * 写进去过的,这一次到此为止——识别每次给的都是整段,再写一遍就把刚改的盖掉了
     */
    fun edited(text: String) {
        val session = current ?: return
        if (session.wrote) discard() else session.base = text
    }

    /** 输入框的字发出去了、或被一条命令换掉了:这一次作废,后面到的结果与出错都不理(不然刚发的那句会被写回输入框) */
    fun discard() {
        if (current == null) return
        current = null
        _state.value = DictationState.Idle
        engine.cancel()
        observer?.stopped(discarded = true)
    }

    /** 离开组合:没收尾的一并作废 */
    fun shutdown() {
        discard()
        engine.shutdown()
    }
}

/**
 * 听写结果怎么接进输入框:已有的字非空且不以空白收尾时,先垫一个空格再接上
 * (「一段一段追加」;句中的空格让 skill 名、命令名读得出来)。
 */
fun composeDictatedText(
    base: String,
    addition: String,
): String {
    if (addition.isBlank()) return base
    val trimmedBase = base.trimEnd()
    if (trimmedBase.isEmpty()) return addition
    return "$trimmedBase $addition"
}

/**
 * 真实现:手机系统的语音识别([SpeechRecognizer])。
 * 不走系统的识别意图(RecognizerIntent):那个要把人领到另一个界面去,回不来半截,
 * 也量不到音量——声纹条没得跳;SpeechRecognizer 在本应用里听,半截流式给、RMS 给声纹条,
 * 是系统提供的那条路里可靠又贴合的一条。识别一般要走系统装的识别服务,离线与否由系统定。
 */
class SystemDictationEngine(private val context: Context) : DictationEngine {
    private val handler = Handler(Looper.getMainLooper())

    /**
     * 正在用的那一份,主线程上才许建与用。每次开听新建一份、丢掉旧的:系统的识别器只有一个监听者的位子,
     * 接着用同一份的话,上一次迟到的结果会报给新的监听者
     */
    private var recognizer: SpeechRecognizer? = null

    private fun recognitionListener(listener: DictationListener) =
        object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) = Unit

            override fun onRmsChanged(rmsdB: Float) {
                // 系统给的响度大约在 -2 到 12 dB 之间:归一到 0..1 给声纹条
                listener.onLevel(((rmsdB + 2f) / 10f).coerceIn(0f, 1f))
            }

            override fun onPartialResults(partialResults: Bundle?) {
                text(partialResults)?.let { listener.onPartial(it) }
            }

            override fun onResults(results: Bundle?) {
                listener.onFinal(text(results).orEmpty())
            }

            override fun onError(error: Int) {
                Log.w(TAG, "听写出错:$error")
                when (error) {
                    SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> listener.onSilence(errorText(error))

                    SpeechRecognizer.ERROR_CLIENT, SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> listener.onClientError(errorText(error))

                    else -> listener.onError(errorText(error))
                }
            }

            override fun onBeginningOfSpeech() = Unit

            override fun onEndOfSpeech() = Unit

            override fun onBufferReceived(buffer: ByteArray?) = Unit

            override fun onEvent(
                eventType: Int,
                params: Bundle?,
            ) = Unit
        }

    override fun start(listener: DictationListener): Boolean {
        if (!SpeechRecognizer.isRecognitionAvailable(context)) {
            listener.onError("这台手机没有可用的语音识别。")
            return false
        }
        onMain {
            recognizer?.destroy()
            val fresh = SpeechRecognizer.createSpeechRecognizer(context).also { recognizer = it }
            fresh.setRecognitionListener(recognitionListener(listener))
            fresh.startListening(
                Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    // 半截流式给,听写才有跟着写的感觉
                    putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                },
            )
        }
        return true
    }

    override fun stop() {
        onMain { recognizer?.stopListening() }
    }

    override fun cancel() {
        onMain {
            recognizer?.destroy()
            recognizer = null
        }
    }

    override fun shutdown() = cancel()

    /** SpeechRecognizer 只许在主线程建与用;调用方不确定在哪个线程,都挪过去(引擎的回调本来就在主线程) */
    private fun onMain(work: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            work()
        } else {
            handler.post(work)
        }
    }

    private fun text(bundle: Bundle?): String? = bundle?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()

    /** 错误码 → 一句人话(空与错:说出了什么) */
    private fun errorText(error: Int): String =
        when (error) {
            SpeechRecognizer.ERROR_NO_MATCH -> "没听清,再试一次"

            SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "没听到说话,再试一次"

            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> MIC_DENIED_TEXT

            else -> "听写出了错,再试一次"
        }

    private companion object {
        const val TAG = "VelaVoice"
    }
}
