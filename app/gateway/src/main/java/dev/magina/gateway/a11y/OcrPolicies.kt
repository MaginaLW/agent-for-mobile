package dev.magina.gateway.a11y

import dev.magina.gateway.core.TextNorm
import dev.magina.gateway.ocr.OcrEngine
import kotlin.math.hypot

// ---------- 1. OCR 与 a11y 融合判定 ----------

internal data class FusionHost(
    val ref: String,
    val box: IntRect,
    val label: String,
    val desc: String,
    val source: String,
)

internal sealed interface FusionDecision {
    data class Fuse(val hostRef: String) : FusionDecision
    data object DropDuplicate : FusionDecision
    data object Standalone : FusionDecision
}

internal object OcrFusionPolicy {
    const val MAX_HOST_AREA_RATIO = 12

    fun decide(
        lineBox: IntRect,
        lineText: String,
        hosts: List<FusionHost>,
        normalize: (String) -> String,
    ): FusionDecision {
        val host = hosts.filter { it.box.contains(lineBox.centerX, lineBox.centerY) }
            .minByOrNull { it.box.area }
            ?.takeIf { it.box.area <= MAX_HOST_AREA_RATIO * lineBox.area }
            ?: return FusionDecision.Standalone
        if (host.source != "a11y") return FusionDecision.Standalone
        if (host.label.isEmpty() && host.desc.isEmpty()) return FusionDecision.Fuse(host.ref)
        val hostNorm = normalize(host.label + host.desc)
        val lineNorm = normalize(lineText)
        val dup = hostNorm.contains(lineNorm) || (lineNorm.contains(hostNorm) && hostNorm.length >= 2)
        return if (dup) FusionDecision.DropDuplicate else FusionDecision.Standalone
    }
}

// ---------- 2. 单通道 + 惰性 2x 局部读回策略 ----------

internal data class ReadbackLine(
    val text: String, val conf: Float,
    val left: Int, val top: Int, val right: Int, val bottom: Int,
)

internal enum class ReadbackPassKind(val wireName: String) {
    BASE_1X("base_1x"), BASE_2X("base_2x"), ENHANCED_1X("enhanced_1x"), ENHANCED_2X("enhanced_2x"),
}

internal data class ReadbackPassOutcome(
    val kind: ReadbackPassKind, val text: String?, val meanConf: Float, val lineCount: Int,
)

internal data class ReadbackResolution(
    val text: String?, val verified: Boolean,
    val matchedPass: ReadbackPassKind?, val diagnosticPass: ReadbackPassKind?,
)

private val STANDALONE_PASS_PRIORITY = listOf(
    ReadbackPassKind.BASE_2X, ReadbackPassKind.BASE_1X,
    ReadbackPassKind.ENHANCED_2X, ReadbackPassKind.ENHANCED_1X,
)

internal fun shouldUpsampleReadbackCrop(width: Int, height: Int): Boolean =
    width in 32..2048 && height in 32..220

internal fun formatReadbackLines(lines: List<ReadbackLine>): String? {
    val deduped = ArrayList<ReadbackLine>(lines.size)
    for (raw in lines) {
        if (raw.text.isBlank()) continue
        val idx = deduped.indexOfFirst {
            it.text == raw.text && OcrEngine.isSameRegionRect(
                it.left, it.top, it.right, it.bottom, raw.left, raw.top, raw.right, raw.bottom,
            )
        }
        when {
            idx < 0 -> deduped.add(raw)
            raw.conf > deduped[idx].conf -> deduped[idx] = raw
        }
    }
    if (deduped.isEmpty()) return null
    val rows = ArrayList<Pair<Pair<Int, Int>, MutableList<ReadbackLine>>>()
    for (line in deduped.sortedWith(compareBy({ it.top }, { it.left }))) {
        val target = rows.lastOrNull()?.takeIf { (anchor, _) ->
            val h = maxOf((anchor.second - anchor.first).coerceAtLeast(1), (line.bottom - line.top).coerceAtLeast(1))
            val overlap = (minOf(anchor.second, line.bottom) - maxOf(anchor.first, line.top)).coerceAtLeast(0)
            overlap * 2 >= h
        }
        if (target != null) target.second.add(line) else rows.add((line.top to line.bottom) to arrayListOf(line))
    }
    return rows.joinToString(" ") { (_, items) ->
        items.sortedWith(compareBy({ it.left }, { it.top })).joinToString(" ") { it.text.trim() }
    }.trim().ifEmpty { null }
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
            .thenBy { STANDALONE_PASS_PRIORITY.indexOf(it.kind).let { i -> if (i < 0) Int.MAX_VALUE else i } },
    )
}

private fun summarizePassOutcome(kind: ReadbackPassKind, lines: List<ReadbackLine>): ReadbackPassOutcome {
    val nonBlank = lines.filter { it.text.isNotBlank() }
    val meanConf = if (nonBlank.isEmpty()) 0f
    else nonBlank.map { if (it.conf.isFinite()) it.conf.toDouble() else 0.0 }.average().toFloat()
    return ReadbackPassOutcome(kind, formatReadbackLines(nonBlank), meanConf, nonBlank.size)
}

internal fun resolveExpectedReadback(
    expected: String,
    allow2x: Boolean,
    runPass: (ReadbackPassKind) -> List<ReadbackLine>,
): ReadbackResolution {
    val wanted = TextNorm.ocr(expected)
    val order = if (allow2x) {
        listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.BASE_2X, ReadbackPassKind.ENHANCED_1X, ReadbackPassKind.ENHANCED_2X)
    } else {
        listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.ENHANCED_1X)
    }
    val outcomes = ArrayList<ReadbackPassOutcome>(order.size)
    for (kind in order) {
        val o = summarizePassOutcome(kind, runPass(kind)).also(outcomes::add)
        if (wanted.isNotEmpty() && o.text != null && TextNorm.ocr(o.text).contains(wanted)) {
            return ReadbackResolution(o.text, verified = true, matchedPass = kind, diagnosticPass = kind)
        }
    }
    val best = selectBestStandalonePass(outcomes)
    return ReadbackResolution(best?.text, verified = false, matchedPass = null, diagnosticPass = best?.kind)
}

internal fun resolveStandaloneReadback(
    allow2x: Boolean,
    runPass: (ReadbackPassKind) -> List<ReadbackLine>,
): ReadbackResolution {
    val primaryKind = if (allow2x) ReadbackPassKind.BASE_2X else ReadbackPassKind.BASE_1X
    val primary = summarizePassOutcome(primaryKind, runPass(primaryKind))
    if (!primary.text.isNullOrBlank() && primary.meanConf >= 0.65f) {
        return ReadbackResolution(primary.text, verified = false, matchedPass = null, diagnosticPass = primaryKind)
    }
    val restKinds = if (allow2x) listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.ENHANCED_1X)
    else listOf(ReadbackPassKind.ENHANCED_1X)
    val best = selectBestStandalonePass(listOf(primary) + restKinds.map { summarizePassOutcome(it, runPass(it)) })
    return ReadbackResolution(best?.text, verified = false, matchedPass = null, diagnosticPass = best?.kind)
}

// ---------- 3. OCR ref 动作前二次校验（1x -> 小字 <60px 2x -> exact_nav 五道护栏） ----------

internal const val SMALL_TEXT_UPSAMPLE_MAX_HEIGHT_PX = 60
internal const val EXACT_NAV_MIN_NORM_LENGTH = 4
internal const val EXACT_NAV_MIN_IOU = 0.75
internal const val EXACT_NAV_MAX_CENTER_DRIFT_RATIO = 0.35f
internal const val EXACT_NAV_OVERLAP_MARGIN_PX = 4

internal data class OcrCandidateLine(val text: String, val conf: Float, val box: IntRect)

internal data class OcrReverifyOutcome(
    val hit: OcrCandidateLine?,
    val observedLines: List<OcrCandidateLine>,
    val usedUpsample2x: Boolean,
    val usedExactNavFallback: Boolean = false,
)

internal data class ExactNavFallbackConfig(
    val expectedLabel: String,
    val expectedScreenBox: IntRect,
    val cropLeft: Int,
    val cropTop: Int,
    val minConf: Float = OcrEngine.MIN_CONF,
    val hasProtectedKeyword: (String) -> Boolean,
)

internal fun isExactNavLabelEligible(label: String): Boolean =
    TextNorm.ocr(label).length >= EXACT_NAV_MIN_NORM_LENGTH

internal fun boxesOverlapWithMargin(a: IntRect, b: IntRect, marginPx: Int = EXACT_NAV_OVERLAP_MARGIN_PX): Boolean =
    a.left - marginPx < b.right && b.left < a.right + marginPx &&
        a.top - marginPx < b.bottom && b.top < a.bottom + marginPx

internal fun shouldTrySmallTextUpsample2x(expectedHeightPx: Int): Boolean =
    expectedHeightPx in 1 until SMALL_TEXT_UPSAMPLE_MAX_HEIGHT_PX

internal fun mapUpsampled2xBoxToPiece(scaled: IntRect, pieceWidth: Int, pieceHeight: Int): IntRect {
    val maxX = pieceWidth.coerceAtLeast(0)
    val maxY = pieceHeight.coerceAtLeast(0)
    val left = (scaled.left / 2).coerceIn(0, maxX)
    val top = (scaled.top / 2).coerceIn(0, maxY)
    return IntRect(left, top, ((scaled.right + 1) / 2).coerceIn(left, maxX), ((scaled.bottom + 1) / 2).coerceIn(top, maxY))
}

internal fun ocrCharBagSim(a: String, b: String): Float {
    if (a.isEmpty() || b.isEmpty()) return 0f
    val bag = HashMap<Char, Int>()
    for (c in a) bag[c] = (bag[c] ?: 0) + 1
    var common = 0
    for (c in b) {
        val n = bag[c] ?: 0
        if (n > 0) { bag[c] = n - 1; common++ }
    }
    return 2f * common / (a.length + b.length)
}

internal fun selectExactNavMatch(
    lines: List<OcrCandidateLine>,
    expectedLabel: String,
    expectedScreenBox: IntRect,
    cropLeft: Int,
    cropTop: Int,
    minConf: Float = OcrEngine.MIN_CONF,
    hasProtectedKeyword: (String) -> Boolean,
): OcrCandidateLine? {
    val wantNorm = TextNorm.ocr(expectedLabel)
    if (wantNorm.length < EXACT_NAV_MIN_NORM_LENGTH || expectedScreenBox.isEmpty || hasProtectedKeyword(expectedLabel)) return null
    val exact = lines.filter { it.conf >= minConf && TextNorm.ocr(it.text) == wantNorm }
    if (exact.size != 1) return null
    val winner = exact.single()
    fun IntRect.toScreen() = IntRect(left + cropLeft, top + cropTop, right + cropLeft, bottom + cropTop)
    val wScreen = winner.box.toScreen()
    val iou = OcrEngine.overlapRatio(
        expectedScreenBox.left, expectedScreenBox.top, expectedScreenBox.right, expectedScreenBox.bottom,
        wScreen.left, wScreen.top, wScreen.right, wScreen.bottom,
    )
    if (iou < EXACT_NAV_MIN_IOU) return null
    val drift = hypot((wScreen.centerX - expectedScreenBox.centerX).toDouble(), (wScreen.centerY - expectedScreenBox.centerY).toDouble()).toFloat()
    if (drift > EXACT_NAV_MAX_CENTER_DRIFT_RATIO * expectedScreenBox.height) return null
    if (lines.any { it !== winner && boxesOverlapWithMargin(wScreen, it.box.toScreen()) && hasProtectedKeyword(it.text) }) return null
    return winner
}

internal fun selectOcrReverifyHit(
    lines: List<OcrCandidateLine>,
    wantNorm: String,
    expectedCenterXInPiece: Int,
    expectedCenterYInPiece: Int,
    expectedHeightPx: Int,
): OcrCandidateLine? {
    val tol = 1.2f * expectedHeightPx
    return lines.mapNotNull { l ->
        val got = TextNorm.ocr(l.text)
        val contains = got.contains(wantNorm) || (wantNorm.contains(got) && got.length >= 2)
        val drift = hypot((l.box.centerX - expectedCenterXInPiece).toDouble(), (l.box.centerY - expectedCenterYInPiece).toDouble()).toFloat()
        val s = ocrCharBagSim(wantNorm, got)
        if (contains || (drift <= tol && s >= 0.4f)) l to (if (contains) 2f + l.conf else s + l.conf * 0.1f) else null
    }.maxByOrNull { it.second }?.first
}

internal fun resolveOcrWithSmallTextUpsample(
    wantNorm: String,
    expectedCenterXInPiece: Int,
    expectedCenterYInPiece: Int,
    expectedHeightPx: Int,
    pieceWidth: Int,
    pieceHeight: Int,
    recognize1x: () -> List<OcrCandidateLine>,
    recognize2x: () -> List<OcrCandidateLine>,
    exactNavConfig: ExactNavFallbackConfig? = null,
    recognize1xExactNav: (() -> List<OcrCandidateLine>)? = null,
): OcrReverifyOutcome {
    val lines1x = recognize1x()
    selectOcrReverifyHit(lines1x, wantNorm, expectedCenterXInPiece, expectedCenterYInPiece, expectedHeightPx)
        ?.let { return OcrReverifyOutcome(it, lines1x, usedUpsample2x = false) }

    var observed = lines1x
    var tried2x = false
    if (shouldTrySmallTextUpsample2x(expectedHeightPx)) {
        tried2x = true
        val mapped2x = recognize2x().map { it.copy(box = mapUpsampled2xBoxToPiece(it.box, pieceWidth, pieceHeight)) }
        selectOcrReverifyHit(mapped2x, wantNorm, expectedCenterXInPiece, expectedCenterYInPiece, expectedHeightPx)
            ?.let { return OcrReverifyOutcome(it, mapped2x, usedUpsample2x = true) }
        if (mapped2x.isNotEmpty()) observed = mapped2x
    }

    if (exactNavConfig != null && recognize1xExactNav != null &&
        isExactNavLabelEligible(exactNavConfig.expectedLabel) && !exactNavConfig.hasProtectedKeyword(exactNavConfig.expectedLabel)
    ) {
        val linesNav = recognize1xExactNav()
        selectExactNavMatch(
            linesNav, exactNavConfig.expectedLabel, exactNavConfig.expectedScreenBox,
            exactNavConfig.cropLeft, exactNavConfig.cropTop, exactNavConfig.minConf, exactNavConfig.hasProtectedKeyword,
        )?.let { return OcrReverifyOutcome(it, linesNav, usedUpsample2x = false, usedExactNavFallback = true) }
        if (linesNav.isNotEmpty()) observed = linesNav
    }
    return OcrReverifyOutcome(null, observed, usedUpsample2x = tried2x)
}
