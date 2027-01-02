#!/usr/bin/env python3
"""把用到的 Material Symbols Rounded 导出成 Compose 的 ImageVector(DESIGN.md「Mobile (Android)」的「图标」)。

手机不打包图标字体:图标是矢量图。按用到的档(名字 + 字重)从 npm 包 @material-symbols 的 SVG 里取路径,
写进 ui/icons/MaterialSymbols.kt。要新图标:在 ICONS 里加一行(名字、字重、用它的图标档),重跑这个脚本。

    python3 scripts/export_material_symbols.py

SVG 取自 jsDelivr 上的 @material-symbols/svg-<字重>(要联网),画布是 0 -960 960 960。只认 <path>;
字重跟图标档走(icon-xs / icon-sm 是 600,icon-md / icon-lg 是 500,见 DESIGN.md 文件头的 typography.mobile-icon-*)。
"""

import pathlib
import re
import sys
import urllib.request
from urllib.parse import urlparse

# (符号名, 字重, 用它的图标档)
ICONS = [
    ("qr_code_scanner", 500, "icon-lg"),
    ("arrow_back", 500, "icon-md"),
    ("refresh", 500, "icon-md"),
    ("link_off", 500, "icon-md"),
    ("settings", 500, "icon-md"),
    # 第 4 步(对话)用的
    ("send", 500, "icon-md"),
    # 停止用「圈里一个方块」的那一个:与 Mac 的 stop.circle 同一个样子。「stop」(单一个方块)在字重 500 下
    # 导出来是空心的,看着像复选框(2026-12-23 看截图基线发现的)
    ("stop_circle", 500, "icon-md"),
    ("expand_more", 500, "icon-sm"),
    ("chevron_right", 500, "icon-sm"),
    ("search", 500, "icon-sm"),
    ("checklist", 500, "icon-sm"),
    ("edit_note", 500, "icon-sm"),
    ("check", 500, "icon-sm"),
    ("close", 500, "icon-sm"),
    ("more_horiz", 500, "icon-sm"),
    ("sailing", 500, "icon-md"),
    # 第 7 步(命令与输入辅助)用的
    ("mic", 500, "icon-md"),
    # 输入条(2026-12-23 照 Claude 手机应用的 Composer 重画):左边一粒「+」,有字时最右是「向上箭头」的发送键
    ("add", 500, "icon-md"),
    ("arrow_upward", 500, "icon-md"),
    # 「+」菜单的五行(DESIGN.md「下拉单」:图标加名称)
    ("image", 500, "icon-md"),
    ("photo_camera", 500, "icon-md"),
    ("description", 500, "icon-md"),
    ("terminal", 500, "icon-md"),
    ("bolt", 500, "icon-md"),
    # 附件块按类型粗分:文档与图片用上面两个,另有音视频、压缩包、其他
    ("movie", 500, "icon-md"),
    ("folder_zip", 500, "icon-md"),
    ("draft", 500, "icon-md"),
    # 对话里的附件:文件用上面的 description,文件夹另有一个(Mac 用系统的文件图标)
    ("folder", 500, "icon-md"),
    # 消息下面那行工具的「复制」(脚注行是小字区,跟着 icon-sm 档)
    ("content_copy", 600, "icon-sm"),
    # 空白页卡片(对话、会话两页)的图标;任务那一页用上面的 checklist
    ("forum", 500, "icon-lg"),
]

OUT = (
    pathlib.Path(__file__).resolve().parent.parent
    / "app/src/main/kotlin/com/gaozimeng/vela/android/ui/icons/MaterialSymbols.kt"
)


CDN = "https://cdn.jsdelivr.net/npm/@material-symbols/svg-%d/rounded/%s.svg"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None                            # 不跟重定向:只认上面写死的这一家(它对这些地址直接回 200)


def fetch(symbol: str, weight: int) -> str:
    # 名字与字重都是上面 ICONS 里写的:先核一遍再拼地址,地址里带不进别的东西;下载前再核一次协议与域名,只向这一家发
    if not re.fullmatch(r"[a-z0-9_]+", symbol) or weight not in {w for _, w, _ in ICONS}:
        sys.exit(f"不认这个图标:{symbol} {weight}")
    url = CDN % (weight, symbol)
    parts = urlparse(url)
    if parts.scheme != "https" or parts.hostname != "cdn.jsdelivr.net":
        sys.exit(f"不认这个地址:{url}")
    with urllib.request.build_opener(NoRedirect).open(url, timeout=30) as response:
        return response.read().decode("utf-8")


def paths_of(svg: str) -> list[str]:
    viewBox = re.search(r'viewBox="([^"]+)"', svg)
    if not viewBox or viewBox.group(1).split() != ["0", "-960", "960", "960"]:
        sys.exit(f"画布不是 0 -960 960 960:{viewBox.group(1) if viewBox else '没有 viewBox'}")
    body = re.sub(r"<path\b[^>]*>", "", svg)
    leftover = re.sub(r"<[^>]+>", "", body).strip()
    if leftover:
        sys.exit(f"SVG 里有 <path> 以外的东西,先看清楚再导出:{leftover[:80]}")
    return re.findall(r'<path\b[^>]*\bd="([^"]+)"', svg)


def kotlin_string(text: str) -> str:
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def main() -> None:
    entries = []
    for symbol, weight, tier in ICONS:
        paths = paths_of(fetch(symbol, weight))
        if not paths:
            sys.exit(f"{symbol} 里没有路径")
        name = "".join(part.capitalize() for part in symbol.split("_"))
        adds = "\n".join(
            f"            addPath(pathData = addPathNodes({kotlin_string(path)}), fill = SolidColor(Color.Black))"
            for path in paths
        )
        entries.append(
            f"    /** {tier} · 字重 {weight} · {symbol} */\n"
            f"    val {name}: ImageVector by lazy {{ materialSymbol(\"{name}\") {{\n{adds}\n    }} }}\n"
        )
        print(f"{symbol} ({weight}):{len(paths)} 条路径")

    header = '''// 由 scripts/export_material_symbols.py 生成,不要手改(DESIGN.md「Mobile (Android)」的「图标」)。
package com.gaozimeng.vela.android.ui.icons

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.graphics.vector.group
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens

/**
 * Material Symbols Rounded:圆头收笔,最接近 Mac 上的 SF Symbols;全应用只用这一种样式。
 * 每个图标按用到的档导出(字重定在路径里),大小在用的时候用 `iconSize(DesignTokens.Typography.icon*)` 给。
 * 取自 npm 包 `@material-symbols/svg-<字重>` 的 `rounded/<名字>.svg`(画布 0 -960 960 960)。
 * 颜色由用它的地方染(`Icon` 的 tint),这里填黑只是占位。
 */
object MaterialSymbols {

'''
    footer = '''}

/**
 * 画布是 y 从 -960 到 0(画布原点在左下):整组往下挪 960,进 0 到 960 的可视区,路径原样照抄
 * (Compose 1.9 起 addPath 是 Builder 的成员,group 是扩展)。
 * 固有大小取 icon-md 那一档占位:用的时候都另给大小,不走这个数。
 */
private fun materialSymbol(name: String, block: ImageVector.Builder.() -> Unit): ImageVector =
    ImageVector.Builder(
        name = name,
        defaultWidth = DesignTokens.Typography.iconMd.size.dp,
        defaultHeight = DesignTokens.Typography.iconMd.size.dp,
        viewportWidth = 960f,
        viewportHeight = 960f,
    ).apply {
        group(translationY = 960f) { block() }
    }.build()
'''
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(header + "\n".join(entries) + footer, encoding="utf-8")
    print(f"写入 {OUT.name}")


if __name__ == "__main__":
    main()
