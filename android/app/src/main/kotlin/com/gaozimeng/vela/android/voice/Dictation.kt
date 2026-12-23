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

    /** 不等识别收尾,现在就停(结果作废) */
    fun cancel()

    /** 这份引擎不要了(离开组合) */
    fun shutdown()
}

/** 听写此刻的状态 */
sealed interface DictationState {
    /** 空闲:按钮是白阶底的一粒胶囊 */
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

    /** 开听那一刻输入框里的字:半截与整句都接在它后面 */
    private var base = ""

    /** 在听 = true:cancel 与重复 start 才有意义 */
    private var listening = false

    /** 这一段的字已经发出去了:识别服务收尾慢一拍,迟到的半截与整句都不再写进输入框 */
    private var discarded = false

    private val engineListener =
        object : DictationListener {
            override fun onPartial(text: String) {
                if (discarded) return
                onText?.invoke(composeDictatedText(base, text))
            }

            override fun onFinal(text: String) {
                listening = false
                _state.value = DictationState.Idle
                if (text.isNotBlank() && !discarded) onText?.invoke(composeDictatedText(base, text))
            }

            override fun onLevel(level: Float) {
                // 收了之后迟到的音量不算:不然按钮又亮回「在听」
                if (listening) _state.value = DictationState.Listening(level)
            }

            override fun onError(text: String) {
                listening = false
                _state.value = DictationState.Idle
                onFailed?.invoke(text)
            }
        }

    /** 点一下语音按钮:空闲开听(拿当前输入框的文字垫底),在听就停。开不起来给一句人话 */
    fun toggle(currentText: String) {
        if (listening) {
            engine.cancel()
            listening = false
            _state.value = DictationState.Idle
            return
        }
        base = currentText
        discarded = false
        if (engine.start(engineListener)) {
            listening = true
            _state.value = DictationState.Listening(level = 0f)
        } else {
            listening = false
            _state.value = DictationState.Idle
        }
    }

    /** 输入框的字发出去了:在听就停,后面到的结果作废(不然刚发的那句会被写回输入框) */
    fun discard() {
        if (listening) toggle("")
        discarded = true
    }

    /** 离开组合:在听的一并停 */
    fun shutdown() {
        if (listening) {
            engine.cancel()
            listening = false
        }
        _state.value = DictationState.Idle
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

    /** 主线程上才许建与用;懒建,第一次按语音按钮才碰 */
    private var recognizer: SpeechRecognizer? = null

    private var listener: DictationListener? = null

    private val recognitionListener =
        object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) = Unit

            override fun onRmsChanged(rmsdB: Float) {
                // 系统给的响度大约在 -2 到 12 dB 之间:归一到 0..1 给声纹条
                listener?.onLevel(((rmsdB + 2f) / 10f).coerceIn(0f, 1f))
            }

            override fun onPartialResults(partialResults: Bundle?) {
                text(partialResults)?.let { listener?.onPartial(it) }
            }

            override fun onResults(results: Bundle?) {
                listener?.onFinal(text(results).orEmpty())
            }

            override fun onError(error: Int) {
                Log.w(TAG, "听写出错:$error")
                listener?.onError(errorText(error))
            }

            override fun onBeginningOfSpeech() = Unit

            override fun onEndOfSpeech() = Unit

            override fun onBufferReceived(buffer: ByteArray?) = Unit

            override fun onEvent(
                eventType: Int,
                params: Bundle?,
            ) = Unit
        }

    override fun start(newListener: DictationListener): Boolean {
        if (!SpeechRecognizer.isRecognitionAvailable(context)) {
            newListener.onError("这台手机没有可用的语音识别。")
            return false
        }
        listener = newListener
        onMain {
            val current =
                recognizer ?: SpeechRecognizer.createSpeechRecognizer(context).also { recognizer = it }
            current.setRecognitionListener(recognitionListener)
            current.startListening(
                Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    // 半截流式给,听写才有跟着写的感觉
                    putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                },
            )
        }
        return true
    }

    override fun cancel() {
        onMain { recognizer?.stopListening() }
    }

    override fun shutdown() {
        onMain {
            recognizer?.destroy()
            recognizer = null
        }
    }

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
