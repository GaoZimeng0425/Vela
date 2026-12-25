package com.gaozimeng.vela.android.ui.markdown

import java.net.IDN

/**
 * 回复里能点开的地址:只认 http / https。回复可能被屏幕内容或网页诱导着写出链接,别的协议(file、intent、
 * javascript……)一律只当文字。[url] 是交给系统浏览器的那一串,[host] 是它实际要去的主机(非英文字母写成 punycode);
 * [disguised]:地址自己就容易看错(带 `用户名@`、主机名里混了别的文字),字面是网址时也要把主机名带出来。
 */
internal data class WebLink(val url: String, val host: String, val disguised: Boolean)

internal fun webLink(destination: String): WebLink? {
    // 浏览器把反斜杠当斜杠:先换掉,显示的主机与打开的才是同一个
    val url = destination.replace('\\', '/')
    val scheme = Scheme.find(url) ?: return null
    if (url.any { it.isWhitespace() || it.isISOControl() || it.category == CharCategory.FORMAT }) return null
    val authority = url.substring(scheme.value.length).takeWhile { it !in "/?#" }
    val hostPort = authority.substringAfterLast('@')
    val host = if (hostPort.startsWith("[")) hostPort.substringBefore(']') + "]" else hostPort.substringBefore(':')
    if (host.isEmpty() || '%' in host) return null
    val ascii = runCatching { IDN.toASCII(host) }.getOrNull() ?: return null
    return WebLink(url, ascii, disguised = '@' in authority || !ascii.equals(host, ignoreCase = true))
}

/** 链接的字面就是它自己的地址:后面不用再写一遍主机名 */
internal fun WebLink.isSpelledBy(label: String): Boolean {
    val written = label.replace('\\', '/').removeSuffix("/")
    val target = url.removeSuffix("/")
    return !disguised && (written == target || written == target.substringAfter("://"))
}

/** 一段文字里的裸网址。只认 ASCII:中文与全角标点到哪儿,网址就到哪儿为止;收尾的标点与没配上的括号不算进去 */
internal fun bareUrls(text: String): List<IntRange> =
    BareUrl.findAll(text).map { it.range.first until it.range.first + trimmedLength(it.value) }.toList()

private fun trimmedLength(url: String): Int {
    var end = url.length
    while (end > 0) {
        val last = url[end - 1]
        val opener = Brackets[last]
        val body = url.substring(0, end)
        val extra = last in ".,;:!?'*_~" || (opener != null && body.count { it == last } > body.count { it == opener })
        if (!extra) break
        end -= 1
    }
    return end
}

private val Scheme = Regex("^https?://", RegexOption.IGNORE_CASE)
private val BareUrl = Regex("""(?<![A-Za-z0-9])[Hh][Tt][Tt][Pp][Ss]?://[!-~&&[^<>"`]]+""")
private val Brackets = mapOf(')' to '(', ']' to '[', '}' to '{')
