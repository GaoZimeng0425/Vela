package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.layout.FirstBaseline
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.node.Node

/**
 * 表格(照 Mac:细线分格,表头加粗)。放得下就按内容的宽,放不下先把宽的列压窄、单元格换行;
 * 每列压到 [MinColumn] 还放不下,表格自己横向滚,不撑宽气泡。
 */
@Composable
internal fun MarkdownTable(table: TableBlock) {
    val rows = table.children().flatMap { section -> section.children().map { it.children().filterIsInstance<TableCell>() } }
    val columns = rows.firstOrNull()?.size ?: return
    BoxWithConstraints {
        val available = constraints.maxWidth
        TableGrid(
            columns = columns,
            available = available,
            modifier =
            Modifier
                .horizontalScroll(rememberScrollState())
                .border(Hairline, VelaColors.glassEdge, RoundedCornerShape(DesignTokens.Radius.sm.dp)),
        ) {
            rows.forEach { cells ->
                cells.forEach { Cell(it) }
            }
        }
    }
}

private fun Node.children(): List<Node> = generateSequence(firstChild) { it.next }.toList()

@Composable
private fun Cell(cell: TableCell) {
    Text(
        text = inlineText(cell),
        style = if (cell.isHeader) VelaType.body.copy(fontWeight = FontWeight.Bold) else VelaType.body,
        color = VelaColors.primary,
        textAlign =
        when (cell.alignment) {
            TableCell.Alignment.CENTER -> TextAlign.Center
            TableCell.Alignment.RIGHT -> TextAlign.End
            else -> TextAlign.Start
        },
        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.sm.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
}

/** 量完记下格线的位置,画的时候照着画:格子里的字按基线挪过,线不能跟着字走 */
private class GridLines {
    var columns: List<Int> = emptyList()
    var rows: List<Int> = emptyList()
}

/** 按行排单元格:同一列同宽,同一行按首行基线对齐 */
@Composable
private fun TableGrid(
    columns: Int,
    available: Int,
    modifier: Modifier,
    content: @Composable () -> Unit,
) {
    val lines = remember { GridLines() }
    val ruled =
        modifier.drawBehind {
            val line = Hairline.toPx()
            lines.columns.forEach { drawLine(VelaColors.glassEdge, Offset(it.toFloat(), 0f), Offset(it.toFloat(), size.height), line) }
            lines.rows.forEach { drawLine(VelaColors.glassEdge, Offset(0f, it.toFloat()), Offset(size.width, it.toFloat()), line) }
        }
    Layout(content, ruled) { cells, _ ->
        val rows = cells.chunked(columns)
        val natural = List(columns) { column -> rows.maxOf { it[column].maxIntrinsicWidth(Constraints.Infinity) } }
        val widths = columnWidths(natural, available, MinColumn.roundToPx())
        val placed = rows.map { row -> row.mapIndexed { column, cell -> cell.measure(Constraints.fixedWidth(widths[column])) } }
        // 每格往下挪到同一行里最低的那条基线上
        val shifts =
            placed.map { row ->
                val lowest = row.maxOf { it[FirstBaseline] }
                row.map { lowest - it[FirstBaseline] }
            }
        val heights = placed.mapIndexed { r, row -> row.indices.maxOf { row[it].height + shifts[r][it] } }
        lines.columns = widths.runningReduce(Int::plus).dropLast(1)
        lines.rows = heights.runningReduce(Int::plus).dropLast(1)
        layout(widths.sum(), heights.sum()) {
            var y = 0
            placed.forEachIndexed { r, row ->
                var x = 0
                row.forEachIndexed { column, cell ->
                    cell.place(x, y + shifts[r][column])
                    x += widths[column]
                }
                y += heights[r]
            }
        }
    }
}

/** 放得下用原宽;否则每列先保 [min](本来更窄的保原宽),剩下的按各列还差多少分;连保底都放不下就都按保底,外面横向滚 */
internal fun columnWidths(
    natural: List<Int>,
    available: Int,
    min: Int,
): List<Int> {
    if (natural.sum() <= available) return natural
    val floor = natural.map { minOf(it, min) }
    val spare = available - floor.sum()
    if (spare <= 0) return floor
    val wanted = (natural.sum() - floor.sum()).toLong()
    return natural.indices.map { floor[it] + (spare.toLong() * (natural[it] - floor[it]) / wanted).toInt() }
}

/** 一列最窄压到这么宽:再窄中文一行只剩三四个字 */
private val MinColumn = TouchTarget * 2
