package com.gaozimeng.vela.android.net

import com.google.rpc.ErrorInfo
import io.grpc.Metadata
import io.grpc.Status
import io.grpc.protobuf.StatusProto

/** 一次失败的调用带回的 `google.rpc.ErrorInfo`;读不出是 null */
fun errorInfo(
    status: Status,
    trailers: Metadata?,
): ErrorInfo? {
    if (trailers == null) return null
    val rpc = runCatching { StatusProto.fromStatusAndTrailers(status, trailers) }.getOrNull()
    val detail = rpc?.detailsList?.firstOrNull { it.`is`(ErrorInfo::class.java) } ?: return null
    return runCatching { detail.unpack(ErrorInfo::class.java) }.getOrNull()
}

/** 错误原因:先认 ErrorInfo,读不到再认 message 冒号前那截(`common.proto` 的错误表) */
fun errorReason(
    status: Status,
    trailers: Metadata?,
): String = errorInfo(status, trailers)?.reason ?: status.description?.substringBefore(':')?.trim().orEmpty()
