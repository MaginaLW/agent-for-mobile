package dev.magina.gateway.a11y

import dev.magina.gateway.core.TextNorm
import dev.magina.gateway.ocr.OcrEngine

internal data class ReadbackLine(
    val text: String,
    val conf: Float,
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
)

internal enum class ReadbackPassKind(val wireName: String) {
    BASE_1X("base_1x"),
    BASE_2X("base_2x"),
    ENHANCED_1X("enhanced_1x"),
    ENHANCED_2X("enhanced_2x"),
}

internal data class ReadbackPassOutcome(
    val kind: ReadbackPassKind,
    val text: String?,
    val meanConf: Float,
    val lineCount: Int,
)

internal data class ReadbackResolution(
    val text: String?,
    val verified: Boolean,
    val matchedPass: ReadbackPassKind?,
    val diagnosticPass: ReadbackPassKind?,
)

private val STANDALONE_PASS_PRIORITY = listOf(
    ReadbackPassKind.BASE_2X,
    ReadbackPassKind.BASE_1X,
    ReadbackPassKind.ENHANCED_2X,
    ReadbackPassKind.ENHANCED_1X,
)

/** 仅对单行/小高度输入栏且 2x 后在 4096x2048 边界内的裁剪启用 2x 放大重识。 */
internal fun shouldUpsampleReadbackCrop(width: Int, height: Int): Boolean =
    width in 32..2048 && height in 32..220

internal fun formatReadbackLines(lines: List<ReadbackLine>): String? {
    val deduped = ArrayList<ReadbackLine>(lines.size)
    for (raw in lines) {
        if (raw.text.isBlank()) continue
        val idx = deduped.indexOfFirst { existing ->
            existing.text == raw.text && OcrEngine.isSameRegionRect(
                existing.left, existing.top, existing.right, existing.bottom,
                raw.left, raw.top, raw.right, raw.bottom,
            )
        }
        when {
            idx < 0 -> deduped.add(raw)
            raw.conf > deduped[idx].conf -> deduped[idx] = raw
        }
    }
    if (deduped.isEmpty()) return null

    // 先按 top/left 排序，再以行锚点垂直重叠 ≥ 0.5*minH 聚类，避免非传递比较器导致同行乱序。
    val byTop = deduped.sortedWith(compareBy({ it.top }, { it.left }))
    val rows = ArrayList<ReadbackRow>()
    for (line in byTop) {
        val targetRow = rows.lastOrNull()?.takeIf { row ->
            sameReadbackRow(row.anchorTop, row.anchorBottom, line.top, line.bottom)
        }
        if (targetRow != null) {
            targetRow.items.add(line)
        } else {
            rows.add(ReadbackRow(line.top, line.bottom, arrayListOf(line)))
        }
    }

    val joined = rows.joinToString(" ") { row ->
        row.items.sortedWith(compareBy({ it.left }, { it.top }))
            .joinToString(" ") { it.text.trim() }
    }.trim()
    return joined.ifEmpty { null }
}

private data class ReadbackRow(
    val anchorTop: Int,
    val anchorBottom: Int,
    val items: MutableList<ReadbackLine>,
)

private fun sameReadbackRow(anchorTop: Int, anchorBottom: Int, lineTop: Int, lineBottom: Int): Boolean {
    val anchorH = (anchorBottom - anchorTop).coerceAtLeast(1)
    val lineH = (lineBottom - lineTop).coerceAtLeast(1)
    val overlap = (minOf(anchorBottom, lineBottom) - maxOf(anchorTop, lineTop)).coerceAtLeast(0)
    // 以较大行高作分母，防止跨行高框把上方与下方的两个独立短行错误聚成同一行
    return overlap * 2 >= maxOf(anchorH, lineH)
}

internal fun selectBestStandalonePass(outcomes: List<ReadbackPassOutcome>): ReadbackPassOutcome? {
    val nonEmpty = outcomes.filter { !it.text.isNullOrBlank() }
    if (nonEmpty.isEmpty()) return null
    val maxConf = nonEmpty.maxOf { if (it.meanConf.isFinite()) it.meanConf else 0f }
    val base2x = nonEmpty.firstOrNull { it.kind == ReadbackPassKind.BASE_2X }
    if (base2x != null && (if (base2x.meanConf.isFinite()) base2x.meanConf else 0f) >= maxConf - 0.10f) {
        return base2x
    }
    return nonEmpty.minWithOrNull(
        compareByDescending<ReadbackPassOutcome> { if (it.meanConf.isFinite()) it.meanConf else Float.NEGATIVE_INFINITY }
            .thenBy { STANDALONE_PASS_PRIORITY.indexOf(it.kind).let { idx -> if (idx < 0) Int.MAX_VALUE else idx } },
    )
}

private fun summarizePassOutcome(kind: ReadbackPassKind, lines: List<ReadbackLine>): ReadbackPassOutcome {
    val nonBlank = lines.filter { it.text.isNotBlank() }
    val formatted = formatReadbackLines(nonBlank)
    val meanConf = if (nonBlank.isEmpty()) {
        0f
    } else {
        nonBlank.map { if (it.conf.isFinite()) it.conf.toDouble() else 0.0 }.average().toFloat()
    }
    return ReadbackPassOutcome(kind, formatted, meanConf, nonBlank.size)
}

internal fun resolveExpectedReadback(
    expected: String,
    allow2x: Boolean,
    runPass: (ReadbackPassKind) -> List<ReadbackLine>,
): ReadbackResolution {
    val wanted = TextNorm.ocr(expected)
    val passOrder = if (allow2x) {
        listOf(
            ReadbackPassKind.BASE_1X,
            ReadbackPassKind.BASE_2X,
            ReadbackPassKind.ENHANCED_1X,
            ReadbackPassKind.ENHANCED_2X,
        )
    } else {
        listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.ENHANCED_1X)
    }
    val outcomes = ArrayList<ReadbackPassOutcome>(passOrder.size)
    for (kind in passOrder) {
        val outcome = summarizePassOutcome(kind, runPass(kind))
        outcomes.add(outcome)
        val candidate = outcome.text
        if (wanted.isNotEmpty() && candidate != null && TextNorm.ocr(candidate).contains(wanted)) {
            return ReadbackResolution(
                text = candidate,
                verified = true,
                matchedPass = kind,
                diagnosticPass = kind,
            )
        }
    }
    val best = selectBestStandalonePass(outcomes)
    return ReadbackResolution(
        text = best?.text,
        verified = false,
        matchedPass = null,
        diagnosticPass = best?.kind,
    )
}

internal fun resolveStandaloneReadback(
    allow2x: Boolean,
    runPass: (ReadbackPassKind) -> List<ReadbackLine>,
): ReadbackResolution {
    val outcomes = ArrayList<ReadbackPassOutcome>(3)
    if (allow2x) {
        val base2x = summarizePassOutcome(ReadbackPassKind.BASE_2X, runPass(ReadbackPassKind.BASE_2X))
        if (!base2x.text.isNullOrBlank() && base2x.meanConf >= 0.65f) {
            return ReadbackResolution(
                text = base2x.text,
                verified = false,
                matchedPass = null,
                diagnosticPass = ReadbackPassKind.BASE_2X,
            )
        }
        outcomes.add(base2x)
        outcomes.add(summarizePassOutcome(ReadbackPassKind.BASE_1X, runPass(ReadbackPassKind.BASE_1X)))
        outcomes.add(summarizePassOutcome(ReadbackPassKind.ENHANCED_1X, runPass(ReadbackPassKind.ENHANCED_1X)))
    } else {
        val base1x = summarizePassOutcome(ReadbackPassKind.BASE_1X, runPass(ReadbackPassKind.BASE_1X))
        if (!base1x.text.isNullOrBlank() && base1x.meanConf >= 0.65f) {
            return ReadbackResolution(
                text = base1x.text,
                verified = false,
                matchedPass = null,
                diagnosticPass = ReadbackPassKind.BASE_1X,
            )
        }
        outcomes.add(base1x)
        outcomes.add(summarizePassOutcome(ReadbackPassKind.ENHANCED_1X, runPass(ReadbackPassKind.ENHANCED_1X)))
    }
    val best = selectBestStandalonePass(outcomes)
    return ReadbackResolution(
        text = best?.text,
        verified = false,
        matchedPass = null,
        diagnosticPass = best?.kind,
    )
}
