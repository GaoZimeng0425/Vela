package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview

/** 占位界面上那一行字。 */
const val PLACEHOLDER_TITLE = "Vela"

/**
 * 空壳阶段的占位界面：居中一行「Vela」。
 * 只用 MaterialTheme 默认值，不做样式决定——主题第 3 步按 DESIGN.md 令牌生成后替换。
 */
@Composable
fun PlaceholderScreen() {
    MaterialTheme {
        Surface(modifier = Modifier.fillMaxSize()) {
            Box(contentAlignment = Alignment.Center) {
                Text(text = PLACEHOLDER_TITLE)
            }
        }
    }
}

/** Roborazzi 的预览扫描把它变成截图回归测试（基线在 src/test/resources/roborazzi）。 */
@Preview
@Composable
internal fun PlaceholderScreenPreview() {
    PlaceholderScreen()
}
