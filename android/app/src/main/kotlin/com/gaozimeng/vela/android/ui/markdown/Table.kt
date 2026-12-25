package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.layout.Layout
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
            rows.forEachIndexed { row, cells ->
                cells.forEachIndexed { column, cell -> Cell(cell, firstRow = row == 0, firstColumn = column == 0) }
            }
        }
    }
}

private fun Node.children(): List<Node> = generateSequence(firstChild) { it.next }.toList()

@Composable
private fun Cell(
    cell: TableCell,
    firstRow: Boolean,
    firstColumn: Boolean,
) {
    Text(
        text = inlineText(cell),
        style = if (cell.isHeader) VelaType.bodyStrong else VelaType.body,
        color = VelaColors.primary,
        textAlign =
        when (cell.alignment) {
            TableCell.Alignment.CENTER -> TextAlign.Center
            TableCell.Alignment.RIGHT -> TextAlign.End
            else -> TextAlign.Start
        },
        modifier =
        Modifier
            .drawBehind {
                val line = Hairline.toPx()
                if (!firstRow) drawLine(VelaColors.glassEdge, Offset.Zero, Offset(size.width, 0f), line)
                if (!firstColumn) drawLine(VelaColors.glassEdge, Offset.Zero, Offset(0f, size.height), line)
            }
            .padding(horizontal = DesignTokens.Spacing.sm.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
}

/** 按行排单元格:同一列同宽,同一行同高 */
@Composable
private fun TableGrid(
    columns: Int,
    available: Int,
    modifier: Modifier,
    content: @Composable () -> Unit,
) {
    Layout(content, modifier) { cells, _ ->
        val rows = cells.chunked(columns)
        val natural = List(columns) { column -> rows.maxOf { it[column].maxIntrinsicWidth(Constraints.Infinity) } }
        val widths = columnWidths(natural, available, MinColumn.roundToPx())
        val placed =
            rows.map { row ->
                val height = row.indices.maxOf { row[it].minIntrinsicHeight(widths[it]) }
                row.mapIndexed { column, cell -> cell.measure(Constraints.fixed(widths[column], height)) }
            }
        layout(widths.sum(), placed.sumOf { it.first().height }) {
            var y = 0
            placed.forEach { row ->
                var x = 0
                row.forEach {
                    it.place(x, y)
                    x += it.width
                }
                y += row.first().height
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
