package com.gaozimeng.vela.android.net

import io.grpc.Metadata
import org.junit.Assert.assertEquals
import org.junit.Test

class TransportTest {
    private val authKey = Metadata.Key.of(AUTH_METADATA_KEY, Metadata.ASCII_STRING_MARSHALLER)

    @Test
    fun theChannelHostBracketsIpv6Literals() {
        assertEquals("192.168.1.5", channelHost("192.168.1.5"))
        assertEquals("mac.local", channelHost("mac.local"))
        assertEquals("[fd7a::1]", channelHost("fd7a::1"))
        assertEquals("[fd7a::1]", channelHost("[fd7a::1]"))
    }

    @Test
    fun everyCallCarriesTheRawTokenInAuthorization() {
        val metadata = authMetadataFor("0123456789abcdef")

        assertEquals(listOf("0123456789abcdef"), metadata.getAll(authKey)?.toList())
    }
}
