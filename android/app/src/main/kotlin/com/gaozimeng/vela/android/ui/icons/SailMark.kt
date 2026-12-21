package com.gaozimeng.vela.android.ui.icons

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.graphics.vector.group
import androidx.compose.ui.unit.dp

/**
 * 应用自己的标记:帆形 logo,在手机上染成白色。
 * 轮廓与另外三处是同一条路径,四处手抄互认、改一处要同步其余三处:Mac 应用图标
 * (Resources/AppIcon.icon/Assets/mark.svg,启动器图标前景 android/app/src/main/res/drawable/ic_launcher_foreground.xml
 * 与它同一条)、菜单栏常驻图标(Sources/StatusSurface/MenuBarSail.swift)、应用图标(本文件,白色)。
 * 画布取轮廓的外接框(x -225…245、y -280…250,470 × 530),长宽比是 47 : 53。
 * 固有的默认大小(47 × 53dp)只是 ImageVector 要求的一个占位,按画布十分之一取:用的时候都另给大小。
 * 颜色跟着用它的地方染。
 */
val SailMark: ImageVector by lazy {
    ImageVector.Builder(
        name = "SailMark",
        defaultWidth = 47.dp,
        defaultHeight = 53.dp,
        viewportWidth = 470f,
        viewportHeight = 530f,
    ).apply {
        group(translationX = 225f, translationY = 280f) {
            addPath(
                pathData =
                addPathNodes(
                    "M -225,-250 L -225,220 Q -225,250 -195,250 L 215,250 Q 245,250 239,221 " +
                        "C 185,-40 -85,-150 -203,-260 Q -225,-280 -225,-250 Z",
                ),
                fill = SolidColor(Color.Black),
            )
        }
    }.build()
}
