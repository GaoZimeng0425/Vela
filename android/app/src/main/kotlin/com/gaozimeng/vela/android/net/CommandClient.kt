package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.proto.CommandServiceGrpc
import com.gaozimeng.vela.android.proto.CompactReply
import com.gaozimeng.vela.android.proto.CompactRequest
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.ListResumableReply
import com.gaozimeng.vela.android.proto.ListResumableRequest
import com.gaozimeng.vela.android.proto.ListSkillsReply
import com.gaozimeng.vela.android.proto.ListSkillsRequest
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.ReloadReply
import com.gaozimeng.vela.android.proto.ReloadRequest
import com.gaozimeng.vela.android.proto.ResumeReply
import com.gaozimeng.vela.android.proto.ResumeRequest
import com.gaozimeng.vela.android.proto.SetEffortReply
import com.gaozimeng.vela.android.proto.SetEffortRequest
import com.gaozimeng.vela.android.proto.SetPermissionModeReply
import com.gaozimeng.vela.android.proto.SetPermissionModeRequest
import com.gaozimeng.vela.android.proto.StartOverReply
import com.gaozimeng.vela.android.proto.StartOverRequest
import com.google.rpc.ErrorInfo
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.MethodDescriptor
import io.grpc.Status
import io.grpc.protobuf.StatusProto
import kotlinx.coroutines.suspendCancellableCoroutine
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

/**
 * 命令的八条一元调用(ADR-0036 第 4 节),在连接的会话([RemoteSession],同一条通道与令牌)上发。
 * 截止时间快败;重试规矩照 `common.proto` 文件头:读类([listResumable]、[listSkills])超时或
 * UNAVAILABLE 后自动重试一次,[setPermissionMode]、[setEffort] 幂等也重试一次;
 * [startOver]、[resume]、[compact]、[reload] **不自动重试**——做没做成看对话流,由用户决定要不要再点。
 *
 * 失败的原因按契约的错误表读:先认 `grpc-status-details-bin` 里 `ErrorInfo.reason`,
 * 读不到再认 status message 冒号前的前缀;冒号后是给人看的原因,原样带回([Failure.detail])。
 */
class CommandClient(
    private val link: RemoteLink,
    /** 一元调用的截止时间(与对话流的 8 秒同量级) */
    private val callTimeoutMs: Long = CALL_TIMEOUT_MS,
) {
    /** 一次调用的结局:成功带着回包;失败带着错误表里的原因、状态码与给人看的那截原因 */
    sealed interface Outcome<out R> {
        data class Ok<R>(val reply: R) : Outcome<R>

        data class Failure(
            val reason: String,
            val code: Status.Code,
            /** message 冒号后给人看的原因(压缩没成的原因在这一截) */
            val detail: String,
        ) : Outcome<Nothing>
    }

    // ── 不自动重试的四条(做没做成看对话流) ──

    /** /new 重新开始:成功后对话流以 conversation_switched 收尾,重开拿新的一场 */
    suspend fun startOver(): Outcome<StartOverReply> = once(StartOverRequest.getDefaultInstance(), CommandServiceGrpc.getStartOverMethod())

    /** /resume 选中一段:切回它 */
    suspend fun resume(id: String): Outcome<ResumeReply> =
        once(ResumeRequest.newBuilder().setId(id).build(), CommandServiceGrpc.getResumeMethod())

    /** /compact 手动压缩一次;回 Mac 给用户的那一句(「已压缩对话上下文」等) */
    suspend fun compact(): Outcome<CompactReply> = once(CompactRequest.getDefaultInstance(), CommandServiceGrpc.getCompactMethod())

    /** /reload 重读配置;回 Mac 拼的那句摘要(手机不另显示,提示行经对话流来) */
    suspend fun reload(): Outcome<ReloadReply> = once(ReloadRequest.getDefaultInstance(), CommandServiceGrpc.getReloadMethod())

    // ── 幂等,超时或断开重试一次 ──

    /** 切权限档(全机一份);变了经对话流推 permission_mode */
    suspend fun setPermissionMode(mode: PermissionMode): Outcome<SetPermissionModeReply> =
        withRetry(SetPermissionModeRequest.newBuilder().setMode(mode).build(), CommandServiceGrpc.getSetPermissionModeMethod())

    /** /effort 切思考强度;变了经对话流推 effort */
    suspend fun setEffort(effort: Effort): Outcome<SetEffortReply> =
        withRetry(SetEffortRequest.newBuilder().setEffort(effort).build(), CommandServiceGrpc.getSetEffortMethod())

    // ── 读类,超时或断开重试一次 ──

    /** /resume 的候选:能切回的旧对话(当前这场除外),最近用过的在前 */
    suspend fun listResumable(): Outcome<ListResumableReply> =
        withRetry(ListResumableRequest.getDefaultInstance(), CommandServiceGrpc.getListResumableMethod())

    /** 「$」弹窗的 skill 候选;`loading` 为真 = Mac 第一次读还没读完,稍后再取 */
    suspend fun listSkills(): Outcome<ListSkillsReply> =
        withRetry(ListSkillsRequest.getDefaultInstance(), CommandServiceGrpc.getListSkillsMethod())

    /** 单次调用,不重试(StartOver、Resume、Compact、Reload) */
    private suspend fun <ReqT, RespT> once(
        request: ReqT,
        method: MethodDescriptor<ReqT, RespT>,
    ): Outcome<RespT> {
        val session = link.session.value ?: return noSession()
        return finish(unaryCall(session, method, request))
    }

    /** 超时或 UNAVAILABLE 重试一次(读类与幂等的写类) */
    private suspend fun <ReqT, RespT> withRetry(
        request: ReqT,
        method: MethodDescriptor<ReqT, RespT>,
    ): Outcome<RespT> {
        val session = link.session.value ?: return noSession()
        var result = unaryCall(session, method, request)
        if (isTransient(result.status)) {
            Log.i(TAG, "重试一次:${method.fullMethodName}")
            result = unaryCall(session, method, request)
        }
        return finish(result)
    }

    private fun noSession(): Outcome.Failure {
        Log.i(TAG, "命令没发:没有连着的会话")
        return Outcome.Failure(reason = "", code = Status.Code.UNAVAILABLE, detail = "")
    }

    private fun <RespT> finish(result: UnaryResult<RespT>): Outcome<RespT> =
        when {
            result.status.isOk && result.message != null -> Outcome.Ok(result.message)

            else -> {
                val reason = reasonFrom(result.status, result.trailers)
                Log.w(TAG, "命令没做成:${result.status.code} $reason")
                Outcome.Failure(
                    reason = reason,
                    code = result.status.code,
                    detail = result.status.description?.substringAfter(':')?.trim().orEmpty(),
                )
            }
        }

    /** 超时或断开才算「可以重试」的错(契约的重试规矩) */
    private fun isTransient(status: Status): Boolean =
        status.code == Status.Code.UNAVAILABLE || status.code == Status.Code.DEADLINE_EXCEEDED

    /**
     * 错误原因:先读 `grpc-status-details-bin` 里的 `google.rpc.ErrorInfo.reason`,
     * 读不到再认 status message 的前缀(冒号前)。`common.proto` 的错误表。
     */
    private fun reasonFrom(
        status: Status,
        trailers: Metadata?,
    ): String {
        if (trailers != null) {
            val rpc =
                try {
                    StatusProto.fromStatusAndTrailers(status, trailers)
                } catch (e: Exception) {
                    null
                }
            val info = rpc?.detailsList?.filterIsInstance<ErrorInfo>()?.firstOrNull()
            if (info != null) return info.reason
        }
        return status.description?.substringBefore(':')?.trim().orEmpty()
    }

    /** 一元调用:带截止时间快败;只在 `onClose` 一处恢复(回包先存着) */
    private class UnaryResult<RespT>(
        val status: Status,
        val trailers: Metadata?,
        val message: RespT?,
    )

    private suspend fun <ReqT, RespT> unaryCall(
        session: RemoteSession,
        method: MethodDescriptor<ReqT, RespT>,
        request: ReqT,
    ): UnaryResult<RespT> =
        suspendCancellableCoroutine { cont ->
            val call =
                session.newCall(method, CallOptions.DEFAULT.withDeadlineAfter(callTimeoutMs, TimeUnit.MILLISECONDS))
            call.start(
                object : ClientCall.Listener<RespT>() {
                    private var message: RespT? = null

                    override fun onMessage(message: RespT) {
                        this.message = message
                    }

                    override fun onClose(status: Status, trailers: Metadata) {
                        // 只在流收尾时恢复,回包先存着:消息到了之后流再断不会恢复两次
                        cont.resume(UnaryResult(status, trailers, message)) {}
                    }
                },
                session.metadata(),
            )
            call.request(1)
            call.sendMessage(request)
            call.halfClose()
            cont.invokeOnCancellation { call.cancel("已取消", null) }
        }

    private companion object {
        /** 一元调用的截止时间 */
        const val CALL_TIMEOUT_MS = 8_000L

        /** 诊断日志的 tag */
        const val TAG = "VelaCommand"
    }
}
