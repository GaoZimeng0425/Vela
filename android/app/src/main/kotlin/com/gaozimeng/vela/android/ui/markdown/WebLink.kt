package com.gaozimeng.vela.android.ui.markdown

import android.icu.text.IDNA

/**
 * 回复里能点开的地址:只认 http / https。回复可能被屏幕内容或网页诱导着写出链接,别的协议(file、intent、
 * javascript……)一律只当文字。[url] 是交给系统浏览器的那一串:协议小写,主机换成算出来的 [host](非英文字母写成
 * punycode),显示的与打开的就是同一个站。[source] 是回复里写的原样;
 * [disguised]:地址自己就容易看错(带 `用户名@`、主机名里混了别的文字),字面是网址时也要把主机名带出来。
 */
internal data class WebLink(val url: String, val host: String, val source: String, val disguised: Boolean)

internal fun webLink(destination: String): WebLink? {
    // 浏览器把反斜杠当斜杠:先换掉,显示的主机与打开的才是同一个
    val source = destination.replace('\\', '/')
    val scheme = Scheme.find(source)?.value ?: return null
    if (source.any { it.isWhitespace() || it.isISOControl() || it.category == CharCategory.FORMAT }) return null
    val authority = source.substring(scheme.length).takeWhile { it !in "/?#" }
    val hostPort = authority.substringAfterLast('@')
    val host = if (hostPort.startsWith("[")) hostPort.substringBefore(']') + "]" else hostPort.substringBefore(':')
    val port = hostPort.substring(minOf(host.length, hostPort.length))
    if (port.isNotEmpty() && !Port.matches(port)) return null
    val ascii = asciiHost(host) ?: return null
    val userInfo = authority.dropLast(hostPort.length)
    val url = scheme.lowercase() + userInfo + ascii + port + source.substring(scheme.length + authority.length)
    return WebLink(url, ascii, source, disguised = '@' in authority || !ascii.equals(host, ignoreCase = true))
}

/** 浏览器会去的那个主机名(UTS46 非过渡处理,`ß`、`ς` 保留);认不出来的回 null */
private fun asciiHost(host: String): String? {
    if (host.startsWith("[")) return host.takeIf { Ipv6.matches(it) }
    if (host.isEmpty() || '%' in host) return null
    val info = IDNA.Info()
    val ascii = StringBuilder()
    Uts46.nameToASCII(host, ascii, info)
    // 连字符的位置浏览器不管(真主机里有 r3---sn 这样的);映射后冒出 / 之类的,浏览器不认
    if (info.errors.any { it !in HyphenErrors }) return null
    return ascii.toString().takeIf { HostName.matches(it) }
}

/** 链接的字面就是它自己的地址:后面不用再写一遍主机名 */
internal fun WebLink.isSpelledBy(label: String): Boolean {
    val written = label.replace('\\', '/').removeSuffix("/")
    val target = source.removeSuffix("/")
    return !disguised && (written == target || written == target.substringAfter("://"))
}

/**
 * 一段文字里的裸网址。只认 ASCII:中文与全角标点到哪儿,网址就到哪儿为止;收尾的标点与没配上的括号不算进去。
 * 主机名还没写完就碰上别的字母(`https://faß.de`)的整段不算:截下来的半截是另一个站。
 */
internal fun bareUrls(text: String): List<IntRange> =
    BareUrl
        .findAll(text)
        .filterNot { cutsAHost(it.value, text, it.range.last + 1) }
        .map { it.range.first until it.range.first + trimmedLength(it.value) }
        .toList()

private fun cutsAHost(
    url: String,
    text: String,
    next: Int,
): Boolean {
    if (next >= text.length || url.substringAfter("://").any { it in "/?#\\" }) return false
    val code = text.codePointAt(next)
    if (isCjk(code)) return url.last() in ".-" || DomainTail.matchesAt(text, endOfCjk(text, next))
    return Character.isLetterOrDigit(code) || Character.getType(code).toByte() in JoinedMarks
}

private fun isCjk(code: Int): Boolean = Character.isLetter(code) && Character.UnicodeScript.of(code) in CjkScripts

private fun endOfCjk(
    text: String,
    from: Int,
): Int {
    var end = from
    while (end < text.length && isCjk(text.codePointAt(end))) end += Character.charCount(text.codePointAt(end))
    return end
}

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

private val Uts46 =
    IDNA.getUTS46Instance(
        IDNA.NONTRANSITIONAL_TO_ASCII or IDNA.NONTRANSITIONAL_TO_UNICODE or IDNA.CHECK_BIDI or IDNA.CHECK_CONTEXTJ,
    )
private val HyphenErrors = setOf(IDNA.Error.HYPHEN_3_4, IDNA.Error.LEADING_HYPHEN, IDNA.Error.TRAILING_HYPHEN)
private val Scheme = Regex("^https?://", RegexOption.IGNORE_CASE)
private val Port = Regex(":[0-9]{0,5}")
private val Ipv6 = Regex("""\[[0-9A-Fa-f:.]+]""")
private val HostName = Regex("""[A-Za-z0-9._\-]+""")
private val BareUrl = Regex("""(?<![A-Za-z0-9])[Hh][Tt][Tt][Pp][Ss]?://[!-~&&[^<>"`]]+""")

/** 中文后面又接着 `.com` 这样的:还是同一个主机名 */
private val DomainTail = Regex("""\.[A-Za-z]""")
private val Brackets = mapOf(')' to '(', ']' to '[', '}' to '{')
private val JoinedMarks = setOf(Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK, Character.FORMAT)
private val CjkScripts =
    setOf(
        Character.UnicodeScript.HAN,
        Character.UnicodeScript.HIRAGANA,
        Character.UnicodeScript.KATAKANA,
        Character.UnicodeScript.HANGUL,
        Character.UnicodeScript.BOPOMOFO,
    )
