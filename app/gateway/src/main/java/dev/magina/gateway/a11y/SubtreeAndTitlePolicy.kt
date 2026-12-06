package dev.magina.gateway.a11y

import android.view.accessibility.AccessibilityNodeInfo
import dev.magina.gateway.core.IntentReadbackChannel
import dev.magina.gateway.core.TextNorm

internal data class SubtreeLabelNode(
    val text: String = "",
    val desc: String = "",
    val isVisibleToUser: Boolean = true,
    val isClickable: Boolean = false,
    val isLongClickable: Boolean = false,
    val isCheckable: Boolean = false,
    val isEditable: Boolean = false,
    val children: List<SubtreeLabelNode> = emptyList(),
)

/** 严格子树标签聚合（fail-closed：仅无嵌套可交互子节点的可点击容器才聚合子孙可读文本）。 */
internal object SubtreeLabelPolicy {
    const val DEFAULT_MAX_DEPTH = 6
    const val DEFAULT_MAX_LENGTH = 120
    const val DEFAULT_MAX_SCAN_DEPTH = 24
    const val DEFAULT_MAX_SCAN_NODES = 64

    fun aggregate(
        node: SubtreeLabelNode,
        maxDepth: Int = DEFAULT_MAX_DEPTH,
        maxLength: Int = DEFAULT_MAX_LENGTH,
        maxScanDepth: Int = DEFAULT_MAX_SCAN_DEPTH,
        maxScanNodes: Int = DEFAULT_MAX_SCAN_NODES,
    ): String = aggregateWith(
        root = node, maxDepth = maxDepth, maxLength = maxLength, maxScanDepth = maxScanDepth, maxScanNodes = maxScanNodes,
        textOf = { it.text }, descOf = { it.desc }, isVisible = { it.isVisibleToUser },
        isClickable = { it.isClickable }, isLongClickable = { it.isLongClickable },
        isCheckable = { it.isCheckable }, isEditable = { it.isEditable },
        childCount = { it.children.size }, childAt = { n, i -> n.children[i] },
    )

    fun aggregate(
        node: AccessibilityNodeInfo,
        maxDepth: Int = DEFAULT_MAX_DEPTH,
        maxLength: Int = DEFAULT_MAX_LENGTH,
        maxScanDepth: Int = DEFAULT_MAX_SCAN_DEPTH,
        maxScanNodes: Int = DEFAULT_MAX_SCAN_NODES,
    ): String = aggregateWith(
        root = node, maxDepth = maxDepth, maxLength = maxLength, maxScanDepth = maxScanDepth, maxScanNodes = maxScanNodes,
        textOf = { it.text?.toString().orEmpty() }, descOf = { it.contentDescription?.toString().orEmpty() },
        isVisible = { it.isVisibleToUser }, isClickable = { it.isClickable },
        isLongClickable = { it.isLongClickable }, isCheckable = { it.isCheckable }, isEditable = { it.isEditable },
        childCount = { it.childCount }, childAt = { n, i -> n.getChild(i) },
    )

    private fun <T> aggregateWith(
        root: T, maxDepth: Int, maxLength: Int, maxScanDepth: Int, maxScanNodes: Int,
        textOf: (T) -> String, descOf: (T) -> String, isVisible: (T) -> Boolean,
        isClickable: (T) -> Boolean, isLongClickable: (T) -> Boolean,
        isCheckable: (T) -> Boolean, isEditable: (T) -> Boolean,
        childCount: (T) -> Int, childAt: (T, Int) -> T?,
    ): String {
        val eligible = isVisible(root) && (isClickable(root) || isLongClickable(root)) &&
            !isEditable(root) && textOf(root).isBlank() && descOf(root).isBlank()
        if (!eligible || maxDepth <= 0 || maxLength <= 0 || maxScanNodes <= 0) return ""
        val scanLimit = maxOf(maxScanDepth, maxDepth)
        val parts = ArrayList<String>()
        var visited = 0
        var rejected = false

        fun visit(cur: T, depth: Int, ancestorVisible: Boolean) {
            if (rejected) return
            if (++visited > maxScanNodes || depth > scanLimit ||
                isClickable(cur) || isLongClickable(cur) || isCheckable(cur) || isEditable(cur)
            ) {
                rejected = true
                return
            }
            val visible = ancestorVisible && isVisible(cur)
            if (visible && depth <= maxDepth) {
                textOf(cur).trim().takeIf { it.isNotEmpty() && it !in parts }?.let(parts::add)
                descOf(cur).trim().takeIf { it.isNotEmpty() && it !in parts }?.let(parts::add)
            }
            for (i in 0 until childCount(cur)) {
                childAt(cur, i)?.let { visit(it, depth + 1, visible) }
                if (rejected) return
            }
        }
        for (i in 0 until childCount(root)) {
            childAt(root, i)?.let { visit(it, 1, true) }
            if (rejected) return ""
        }
        if (parts.isEmpty()) return ""
        val joined = parts.joinToString(" ")
        return if (joined.length <= maxLength) joined else joined.take(maxLength).trimEnd()
    }
}

// ---------- 会话标题识别策略（生产与 debug 宏同源复用） ----------

internal data class ConversationTitleElement(
    val text: String,
    val description: String,
    val source: String,
    val confidence: Double?,
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
)

internal data class ConversationTitleObservation(
    val label: String,
    val channel: IntentReadbackChannel,
    val source: String,
)

internal object ConversationTitlePolicy {
    private val NOISE_PATTERNS = listOf(
        Regex("^\\d{1,2}:\\d{2}$"),
        Regex("^\\d{1,3}%$"),
        Regex("^\\d+(\\.\\d+)?\\s*[KMG]?B/s$", RegexOption.IGNORE_CASE),
        Regex("^[\\p{Punct}\\s·•]+$"),
    )

    fun isTrustedForRecognition(source: String, confidence: Double?): Boolean = when (source) {
        "a11y" -> true
        "ocr", "fused" -> confidence != null && confidence.isFinite() && confidence >= MIN_RECOGNITION_OCR_CONFIDENCE
        else -> false
    }

    fun isInToolbarBand(
        left: Int, top: Int, right: Int, bottom: Int,
        regionLeft: Int, regionTop: Int, regionWidth: Int, regionHeight: Int,
    ): Boolean {
        if (regionWidth <= 0 || regionHeight <= 0 || right <= left || bottom <= top) return false
        if (left < regionLeft || top < regionTop || right > regionLeft + regionWidth || bottom > regionTop + regionHeight) return false
        val cx = left + (right - left) / 2
        val cy = top + (bottom - top) / 2
        return cy in (regionTop + (regionHeight * 0.02).toInt())..(regionTop + (regionHeight * 0.12).toInt()) &&
            cx in (regionLeft + (regionWidth * 0.30).toInt())..(regionLeft + (regionWidth * 0.70).toInt())
    }

    fun isStatusBarNoise(label: String): Boolean {
        val trimmed = label.trim()
        return trimmed.isEmpty() || NOISE_PATTERNS.any { it.matches(trimmed) }
    }

    fun readTitle(
        elements: List<ConversationTitleElement>,
        regionLeft: Int, regionTop: Int, regionWidth: Int, regionHeight: Int,
        blockingOverlay: Boolean,
    ): ConversationTitleObservation? {
        if (blockingOverlay || regionWidth <= 0 || regionHeight <= 0) return null
        val candidates = elements.mapNotNull { el ->
            if (!isTrustedForRecognition(el.source, el.confidence)) return@mapNotNull null
            if (!isInToolbarBand(el.left, el.top, el.right, el.bottom, regionLeft, regionTop, regionWidth, regionHeight)) return@mapNotNull null
            val raw = el.text.trim().ifEmpty { el.description.trim() }
            if (isStatusBarNoise(raw)) return@mapNotNull null
            ConversationTitleObservation(
                label = raw,
                channel = if (el.source == "a11y") IntentReadbackChannel.A11Y else IntentReadbackChannel.OCR,
                source = el.source,
            )
        }
        if (candidates.isEmpty()) return null
        val pool = candidates.filter { it.channel == IntentReadbackChannel.A11Y }.ifEmpty { candidates }
        val unique = LinkedHashMap<String, ConversationTitleObservation>()
        for (c in pool) TextNorm.label(c.label).takeIf(String::isNotEmpty)?.let { unique.putIfAbsent(it, c) }
        return if (unique.size == 1) unique.values.first() else null
    }
}
