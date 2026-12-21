package com.gaozimeng.vela.android.net

import io.grpc.ManagedChannel
import io.grpc.Metadata
import io.grpc.okhttp.OkHttpChannelBuilder
import java.util.concurrent.TimeUnit

/** 每次调用都带的 metadata 键(proto/vela/remote/v1/common.proto 文件头) */
const val AUTH_METADATA_KEY = "authorization"

private val authKey = Metadata.Key.of(AUTH_METADATA_KEY, Metadata.ASCII_STRING_MARSHALLER)

/** 每次调用都带的 metadata:`authorization` = 令牌原文,不带「Bearer 」前缀 */
fun authMetadataFor(token: String): Metadata = Metadata().apply { put(authKey, token) }

/**
 * 传给 gRPC 通道的主机名。IPv6 字面量要带方括号(「fd7a::1」在 gRPC 的目标串里靠方括号与端口分开),
 * 没带的补上;已经是「[fd7a::1]」或 IPv4 / 域名的原样返回
 */
fun channelHost(host: String): String =
    if (host.contains(':') && !host.startsWith("[")) "[$host]" else host

/**
 * 到 Mac 的一条明文 HTTP/2 通道(自 herdr 的 GrpcTransportParams.kt 搬来,数值按 common.proto):
 * keepalive 15 秒、超时 10 秒、没有调用时也发;收向一条消息最多 32 MiB。
 * 一条通道上的调用共用一条连接;任意时刻只留一条,重建前先关掉旧的
 */
fun openChannel(host: String, port: Int): ManagedChannel =
    OkHttpChannelBuilder
        .forAddress(channelHost(host), port)
        .usePlaintext()
        .keepAliveTime(15, TimeUnit.SECONDS)
        .keepAliveTimeout(10, TimeUnit.SECONDS)
        .keepAliveWithoutCalls(true)
        .maxInboundMessageSize(32 * 1024 * 1024)
        .build()
