package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.style.TextDecoration
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** 链接、裸网址、删除线的读法,与流式写到一半时先扣下什么 */
@RunWith(RobolectricTestRunner::class)
class MarkdownInlineTest {
    private fun inline(markdown: String): AnnotatedString = inlineText(parseMarkdown(markdown).firstChild)

    private fun AnnotatedString.urls(): List<String> =
        getLinkAnnotations(0, length).map { (it.item as LinkAnnotation.Url).url }

    @Test
    fun httpLinksAreClickableAndShowTheirRealHost() {
        val text = inline("看[官方文档](https://example.com/a)。")

        assertEquals("看官方文档 (example.com)。", text.text)
        assertEquals(listOf("https://example.com/a"), text.urls())
    }

    /** 字面上写着一个网址、点开是另一个:后面带出真的那个主机名 */
    @Test
    fun aLabelThatLooksLikeAnotherSiteStillShowsTheRealHost() {
        assertEquals("https://good.com (evil.com)", inline("[https://good.com](https://evil.com)").text)
        assertEquals("https://good.com@evil.com (evil.com)", inline("https://good.com@evil.com").text)
        // 反斜杠在浏览器里当斜杠:主机是 evil.com
        assertEquals("点这 (evil.com)", inline("[点这](<https://evil.com\\\\@good.com>)").text)
    }

    /** 主机名里混了别的文字的字母:按浏览器实际去的那个写出来 */
    @Test
    fun aNonAsciiHostIsSpelledOutInPunycode() {
        val text = inline("[https://аpple.com](https://аpple.com)")

        assertEquals("https://аpple.com (xn--pple-43d.com)", text.text)
    }

    /** 网址本身就是那几个字:不重复写主机名 */
    @Test
    fun bareUrlsAreRecognizedAndStopBeforeChinesePunctuation() {
        val text = inline("见 https://example.com/x_(y)。还有(http://a.cn/b),以及 https://c.io.")

        assertEquals("见 https://example.com/x_(y)。还有(http://a.cn/b),以及 https://c.io.", text.text)
        assertEquals(listOf("https://example.com/x_(y)", "http://a.cn/b", "https://c.io"), text.urls())
    }

    @Test
    fun otherSchemesAreJustText() {
        for (url in listOf("file:///etc/passwd", "intent://x#Intent;end", "javascript:alert(1)", "tel:10086", "/a/b")) {
            val text = inline("[点我]($url)")

            assertEquals("点我", text.text)
            assertEquals(url, emptyList<String>(), text.urls())
        }
    }

    @Test
    fun urlsInInlineCodeStayPlain() {
        assertEquals(emptyList<String>(), inline("跑 `curl https://example.com`").urls())
    }

    @Test
    fun strikethroughIsDrawnThrough() {
        val text = inline("~~旧的~~ 新的,大约 3~5 个")

        assertEquals("旧的 新的,大约 3~5 个", text.text)
        val struck = text.spanStyles.filter { it.item.textDecoration == TextDecoration.LineThrough }
        assertEquals(listOf(0 to 2), struck.map { it.start to it.end })
    }

    /** 不渲染 HTML,但字不能丢:没加反引号的泛型、表格里的换行 */
    @Test
    fun rawHtmlKeepsItsTextAndBrBreaksTheLine() {
        assertEquals("返回 List<String> 一行\n两行", inline("返回 List<String> 一行<br>两行").text)
    }

    @Test
    fun aHalfWrittenTableIsHeldBackUntilItsDelimiterRowIsDone() {
        assertEquals("前文\n\n", stableDraft("前文\n\n| 层 | 角色 |"))
        assertEquals("前文\n\n", stableDraft("前文\n\n| 层 | 角色 |\n|---|"))
        val whole = "前文\n\n| 层 | 角色 |\n|---|---|\n| 运"
        assertEquals(whole, stableDraft(whole))
    }

    @Test
    fun pipesThatAreNotATableAreNotHeldBack() {
        val code = "```\n| a |"
        assertEquals(code, stableDraft(code))
        val prose = "用 a | b 表示或"
        assertEquals(prose, stableDraft(prose))
    }

    private fun AnnotatedString.opens() = urls().single()

    /** 显示的主机与交给浏览器的是同一串,按浏览器的映射(UTS46 非过渡)算 */
    @Test
    fun theHostShownIsTheHostOpened() {
        for ((host, ascii) in listOf(
            "faß.de" to "xn--fa-hia.de",
            "βόλος.com" to "xn--nxasmm1c.com",
            "аррӏе.com" to "xn--80ak6aa92e.com",
            "evil。com" to "evil.com",
            "evil．com" to "evil.com",
        )) {
            val text = inline("[$host](https://$host/login)")

            assertEquals(host, "https://$ascii/login", text.opens())
            assertEquals(host, "$host ($ascii)", text.text)
        }
    }

    @Test
    fun aHostTheBrowserWouldRefuseIsNotALink() {
        for (url in listOf("https://xn--a.com", "https://a..b.com", "https://ab／c.com", "https://a.com:8x", "https://אa.com")) {
            assertEquals(url, emptyList<String>(), inline("[点]($url)").urls())
        }
        // 两个连字符在三四位是常见的真主机
        assertEquals("https://r3---sn-a.example.com", inline("[看](https://r3---sn-a.example.com)").opens())
    }

    @Test
    fun theSchemeIsLowercasedAndPortAndPathAreKept() {
        assertEquals("https://user@example.com:8443/A?b=C#D", inline("[点](<HTTPS://user@Example.COM:8443/A?b=C#D>)").opens())
        assertEquals("http://[::1]:80/", inline("[点](<Http://[::1]:80/>)").opens())
    }

    /** 裸网址断在字母上是半截主机,整段不做链接;断在中文与全角标点上、或已经进了路径的照旧 */
    @Test
    fun aBareUrlCutInsideItsHostIsNotALink() {
        for (text in listOf("https://faß.de/login", "https://gοogle.com", "https://paypaӏ.com", "https://examplé.com")) {
            assertEquals(text, emptyList<String>(), inline(text).urls())
            assertEquals(text, inline(text).text)
        }
        assertEquals(listOf("https://a.cn"), inline("https://a.cn打开看看").urls())
        assertEquals(listOf("https://a.cn"), inline("https://a.cn。好").urls())
        assertEquals(listOf("https://a.cn/x"), inline("https://a.cn/xß").urls())
    }

    /** 断在点或连字符后面、紧跟中日韩文字:主机名没写完,「http://www」是另一个地址 */
    @Test
    fun aHostContinuingInChineseIsNotCutToALink() {
        for (text in listOf("http://www.中文.com", "www 是 http://www.baidu中国.com 吗", "https://my-中文.cn")) {
            assertEquals(text, emptyList<String>(), inline(text).urls())
        }
        assertEquals(listOf("https://a.com"), inline("见 https://a.com。").urls())
        assertEquals(listOf("https://a.com"), inline("https://a.com是").urls())
    }

    @Test
    fun directionOverridesAreDroppedFromTheWholeReply() {
        val text = inline("前\u202E文 [看\u2066这](https://a.com) 与 `co\u202Dde`")

        assertEquals("前文 看这 (a.com) 与 code", text.text)
    }

    @Test
    fun aTableThatNeverMatchesIsNotHiddenForGood() {
        for (draft in listOf(
            "| a | b |\n|---|---\n| 1 | 2",
            "| a \\| b | c |\n|---|---|\n| 1",
            "| a | b |\n|---|\n",
            "| a | b |\n| 不是分隔行",
            "| a |\n| b |\n| c |",
        )) {
            assertEquals(draft, draft, stableDraft(draft))
        }
    }
}
