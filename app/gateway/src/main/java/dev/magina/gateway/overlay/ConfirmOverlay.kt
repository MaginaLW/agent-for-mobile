package dev.magina.gateway.overlay

import android.app.KeyguardManager
import android.content.*
import android.graphics.*
import android.os.*
import android.provider.Settings
import android.util.Log
import android.view.*
import android.widget.*
import androidx.core.content.ContextCompat
import dev.magina.gateway.core.*
import dev.magina.gateway.testing.TestConfirmationDecision
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.math.roundToLong

data class ConfirmCardTarget(val left: Int, val top: Int, val right: Int, val bottom: Int, val backgroundColor: Int)

/** 确认卡取证可见性判据：采左侧内边距竖带，按通道容差比对底色。 */
fun confirmCardVisibleInCapture(
    target: ConfirmCardTarget, width: Int, height: Int,
    pixelAt: (x: Int, y: Int) -> Int, tolerance: Int = 28, minMatchRatio: Double = 0.8,
): Boolean {
    val l = target.left.coerceAtLeast(0); val t = target.top.coerceAtLeast(0)
    val r = target.right.coerceAtMost(width); val b = target.bottom.coerceAtMost(height)
    if (r - l < 48 || b - t < 48) return false
    var sampled = 0; var matched = 0
    for (y in (t + 6 until b - 6) step ((b - t) / 12).coerceAtLeast(1)) {
        for (x in (l + 6 until (l + 40).coerceAtMost(r)) step 8) {
            sampled++
            val c = pixelAt(x, y)
            if (intArrayOf(16, 8, 0).all { s -> abs(((c shr s) and 0xFF) - ((target.backgroundColor shr s) and 0xFF)) <= tolerance }) matched++
        }
    }
    return sampled > 0 && matched.toDouble() / sampled >= minMatchRatio
}

internal enum class ConfirmOverlayWindowKind { ACCESSIBILITY_OVERLAY, APPLICATION_OVERLAY, UNAVAILABLE }

internal fun chooseConfirmOverlayWindowKind(accessibilityHostAvailable: Boolean, canDrawOverlays: Boolean) = when {
    accessibilityHostAvailable -> ConfirmOverlayWindowKind.ACCESSIBILITY_OVERLAY
    canDrawOverlays -> ConfirmOverlayWindowKind.APPLICATION_OVERLAY
    else -> ConfirmOverlayWindowKind.UNAVAILABLE
}

internal const val CONFIRM_OVERLAY_MAX_WIDTH_DP = 720
internal const val CONFIRM_OVERLAY_BOTTOM_OFFSET_DP = 12
internal const val CONFIRM_OVERLAY_HORIZONTAL_MARGIN_DP = 16
internal const val CONFIRM_OVERLAY_MAX_HEIGHT_FRACTION = 0.50
internal const val CONFIRM_OVERLAY_LOCK_RECEIVER_FLAGS = ContextCompat.RECEIVER_EXPORTED

internal data class ConfirmOverlayWindowLayout(
    val width: Int, val height: Int, val gravity: Int, val yOffsetPx: Int,
    val flags: Int, val fitSystemBarsAndCutout: Boolean, val fitIme: Boolean, val maxBodyHeightPx: Int?,
)

internal fun confirmOverlayWindowLayout(displayWidthPx: Int, displayHeightPx: Int = 0, density: Float): ConfirmOverlayWindowLayout {
    val okD = density.isFinite() && density > 0f
    val d = if (okD) density.toDouble() else 1.0
    val width = if (!okD || displayWidthPx <= 0) WindowManager.LayoutParams.MATCH_PARENT else {
        val maxW = (CONFIRM_OVERLAY_MAX_WIDTH_DP * d).roundToLong()
        val m = (CONFIRM_OVERLAY_HORIZONTAL_MARGIN_DP * d).roundToLong()
        if (maxW in 1L..Int.MAX_VALUE && m in 0L..Int.MAX_VALUE && displayWidthPx.toLong() > maxW + m * 2L) maxW.toInt()
        else WindowManager.LayoutParams.MATCH_PARENT
    }
    val rawOff = (CONFIRM_OVERLAY_BOTTOM_OFFSET_DP * d).roundToLong().coerceIn(1L, Int.MAX_VALUE.toLong())
    val yOff = if (displayHeightPx > 0) rawOff.coerceAtMost((displayHeightPx / 8).coerceAtLeast(1).toLong()).toInt() else rawOff.toInt()
    val maxBody = if (displayHeightPx > 0) {
        val maxCard = (displayHeightPx * CONFIRM_OVERLAY_MAX_HEIGHT_FRACTION).roundToLong().coerceIn(1L, displayHeightPx.toLong())
        val chrome = 80L + (80.0 * d).roundToLong().coerceAtLeast(0L)
        val minBody = (80.0 * d).roundToLong().coerceIn(1L, (displayHeightPx / 3).coerceAtLeast(1).toLong())
        (maxCard - chrome).coerceAtLeast(minBody).coerceAtMost(maxCard).toInt()
    } else null
    return ConfirmOverlayWindowLayout(
        width, WindowManager.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL, yOff,
        WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
        fitSystemBarsAndCutout = true, fitIme = false, maxBodyHeightPx = maxBody,
    )
}

internal data class ConfirmOverlayDeviceState(val isKeyguardLocked: Boolean, val isDeviceLocked: Boolean, val isInteractive: Boolean) {
    val shouldHideOverlay: Boolean get() = isKeyguardLocked || isDeviceLocked || !isInteractive
}

internal val CONFIRM_OVERLAY_LOCK_BROADCAST_ACTIONS = setOf(Intent.ACTION_SCREEN_OFF, Intent.ACTION_SCREEN_ON, Intent.ACTION_USER_PRESENT)
internal fun isConfirmOverlayLockBroadcastAction(action: String?) = action != null && action in CONFIRM_OVERLAY_LOCK_BROADCAST_ACTIONS
internal fun shouldAllowOverlayReattachOnBroadcast(action: String?) = action != Intent.ACTION_SCREEN_OFF && action != Intent.ACTION_SCREEN_ON
internal fun resolveConfirmOverlayDeviceState(
    isKeyguardLocked: Boolean?, isDeviceLocked: Boolean?, isInteractive: Boolean?, broadcastAction: String? = null,
) = ConfirmOverlayDeviceState(
    isKeyguardLocked ?: true, isDeviceLocked ?: true,
    if (broadcastAction == Intent.ACTION_SCREEN_OFF) false else isInteractive ?: false,
)

/** 确认卡锁屏隐私与硬件帧提交统一状态机（首帧与解锁重挂共用代次化 draw + frameCommit 围栏）。 */
internal class ConfirmOverlayVisibilityController {
    enum class Phase { NOT_STARTED, INITIAL_ATTACHING, EVIDENCE_PENDING, ARMED, CLOSED }
    sealed class Action {
        data object NoOp : Action()
        data class AttachInitial(val generation: Int) : Action()
        data class InitialFrameCommitted(val generation: Int) : Action()
        data object FailLockedBeforeShown : Action()
        data class DetachAndFailLocked(val generation: Int) : Action()
        data class DetachForLock(val generation: Int) : Action()
        data class ReattachAfterUnlock(val generation: Int) : Action()
        data class EnableButtons(val generation: Int) : Action()
    }

    private var phase = Phase.NOT_STARTED; private var attached = false; private var generation = 0
    private var locked = false; private var commitReg = false; private var drawSeen = false; private var commitSeen = false

    @Synchronized fun phase() = phase
    @Synchronized fun isAttached() = attached
    @Synchronized fun currentGeneration() = generation
    @Synchronized fun isLocked() = locked

    @Synchronized fun beginInitialAttach(state: ConfirmOverlayDeviceState): Action {
        if (phase != Phase.NOT_STARTED) return Action.NoOp
        locked = state.shouldHideOverlay
        if (locked) { phase = Phase.CLOSED; return Action.FailLockedBeforeShown }
        phase = Phase.INITIAL_ATTACHING; attached = true; generation++; resetFence()
        return Action.AttachInitial(generation)
    }

    @Synchronized fun registerFrameCommit(gen: Int): Boolean =
        if (!awaitingFence(gen) || commitReg) false else { commitReg = true; true }

    @Synchronized fun observeDraw(gen: Int): Action =
        if (!awaitingFence(gen) || !commitReg || drawSeen) Action.NoOp else { drawSeen = true; progress(gen) }

    @Synchronized fun observeFrameCommitted(gen: Int): Action =
        if (!awaitingFence(gen) || !commitReg || commitSeen) Action.NoOp else { commitSeen = true; progress(gen) }

    @Synchronized fun onEvidenceReady(): Action {
        if (phase != Phase.EVIDENCE_PENDING) return Action.NoOp
        phase = Phase.ARMED
        return if (attached && !locked && fenceDone()) Action.EnableButtons(generation) else Action.NoOp
    }

    @Synchronized fun onDeviceStateChanged(state: ConfirmOverlayDeviceState, allowReattach: Boolean = true): Action {
        if (phase == Phase.CLOSED || phase == Phase.NOT_STARTED) return Action.NoOp
        if (state.shouldHideOverlay) {
            locked = true; val prev = generation; val was = attached
            if (phase == Phase.INITIAL_ATTACHING) {
                phase = Phase.CLOSED; attached = false; generation++; resetFence()
                return if (was) Action.DetachAndFailLocked(prev) else Action.FailLockedBeforeShown
            }
            if (!was) return Action.NoOp
            attached = false; generation++; resetFence()
            return Action.DetachForLock(prev)
        }
        if (attached) { locked = false; return Action.NoOp }
        if (!allowReattach) return Action.NoOp
        locked = false; attached = true; generation++; resetFence()
        return Action.ReattachAfterUnlock(generation)
    }

    @Synchronized fun canAcceptOverlayDecision(gen: Int, state: ConfirmOverlayDeviceState) =
        !state.shouldHideOverlay && phase == Phase.ARMED && attached && !locked && gen == generation && fenceDone()

    @Synchronized fun close(): Boolean = attached.also { phase = Phase.CLOSED; attached = false; generation++; resetFence() }

    private fun awaitingFence(gen: Int) = phase != Phase.NOT_STARTED && phase != Phase.CLOSED && attached && !locked && gen == generation
    private fun fenceDone() = commitReg && drawSeen && commitSeen
    private fun resetFence() { commitReg = false; drawSeen = false; commitSeen = false }
    private fun progress(gen: Int): Action = when {
        !fenceDone() -> Action.NoOp
        phase == Phase.INITIAL_ATTACHING -> { phase = Phase.EVIDENCE_PENDING; Action.InitialFrameCommitted(gen) }
        phase == Phase.ARMED -> Action.EnableButtons(gen)
        else -> Action.NoOp
    }
}

/** 统一安全门内部确认悬浮窗：默认 90s 超时，锁屏自动隐藏/解锁重挂，唯一批准路径。 */
object ConfirmOverlay {
    @Volatile var isAwaitingDecision: Boolean = false; private set
    internal const val DEFAULT_CONFIRM_TIMEOUT_MS = 90_000L
    private const val LOCK_POLL_MS = 200L
    val CARD_BACKGROUND_COLOR: Int = Color.parseColor("#F2222222")

    private class MaxHeightScrollView(ctx: Context, private val maxH: Int) : ScrollView(ctx) {
        override fun onMeasure(wSpec: Int, hSpec: Int) {
            val capped = if (maxH > 0) {
                val b = if (MeasureSpec.getMode(hSpec) == MeasureSpec.UNSPECIFIED) maxH else minOf(MeasureSpec.getSize(hSpec), maxH)
                MeasureSpec.makeMeasureSpec(b, MeasureSpec.AT_MOST)
            } else hSpec
            super.onMeasure(wSpec, capped)
        }
    }

    private class FrameFenceHandle(private val card: LinearLayout) {
        var preDraw: ViewTreeObserver.OnPreDrawListener? = null
        var draw: ViewTreeObserver.OnDrawListener? = null
        var commit: Runnable? = null
        var detached = false; private set

        fun detach() {
            detached = true
            val obs = card.viewTreeObserver
            preDraw?.let { preDraw = null; if (obs.isAlive) runCatching { obs.removeOnPreDrawListener(it) } }
            draw?.let { l ->
                draw = null
                if (obs.isAlive) try { obs.removeOnDrawListener(l) } catch (_: IllegalStateException) {
                    card.post { val cur = card.viewTreeObserver; if (cur.isAlive) runCatching { cur.removeOnDrawListener(l) } }
                }
            }
            commit?.let { commit = null; if (obs.isAlive) runCatching { obs.unregisterFrameCommitCallback(it) } }
        }
    }

    private fun lockedError() = GatewayError(ErrorCode.E_BLOCKED, "设备处于锁屏或息屏状态，禁止在锁屏上展示确认卡", "overlay", fallback = SafetyFallbacks.OVERLAY_LOCKED)

    private fun mappedFailure(op: String, cause: Throwable): GatewayError {
        val root = (cause as? ExecutionException)?.cause ?: cause
        if (root is GatewayError) return root
        val code = if (root is SecurityException) ErrorCode.E_PERM_MISSING else ErrorCode.E_CHANNEL_DOWN
        return GatewayError(
            code, "确认悬浮窗${op}失败：${root.javaClass.simpleName}: ${root.message.orEmpty()}", "overlay",
            fallback = if (code == ErrorCode.E_PERM_MISSING) SafetyFallbacks.OVERLAY_PERMISSION_MISSING else SafetyFallbacks.OVERLAY_CHANNEL_DOWN,
        ).apply { initCause(root) }
    }

    private fun setButtonsEnabled(group: LinearLayout, enabled: Boolean) {
        for (i in 0 until group.childCount) when (val c = group.getChildAt(i)) {
            is Button -> c.isEnabled = enabled
            is LinearLayout -> setButtonsEnabled(c, enabled)
        }
    }

    private fun layoutParams(layout: ConfirmOverlayWindowLayout, winType: Int) =
        WindowManager.LayoutParams(layout.width, layout.height, winType, layout.flags, PixelFormat.TRANSLUCENT).apply {
            gravity = layout.gravity; y = layout.yOffsetPx
            var insets = 0
            if (layout.fitSystemBarsAndCutout) insets = insets or WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()
            if (layout.fitIme) insets = insets or WindowInsets.Type.ime()
            fitInsetsTypes = insets
        }

    @Synchronized
    fun ask(
        context: Context,
        actionDesc: String,
        overlayHost: Context? = null,
        timeoutMs: Long = DEFAULT_CONFIRM_TIMEOUT_MS,
        onShownBeforeButtonsEnabled: (ConfirmCardTarget?) -> Unit = {},
        onDecisionObserved: (TestConfirmationDecision, ApprovalChannel?) -> Unit = { _, _ -> },
        notification: ConfirmNotificationRequest? = null,
    ): Boolean {
        if (Looper.myLooper() == Looper.getMainLooper()) throw GatewayError(
            ErrorCode.E_CHANNEL_DOWN, "统一安全门不能在主线程等待确认", "overlay", fallback = SafetyFallbacks.OVERLAY_CHANNEL_DOWN,
        )
        val kind = chooseConfirmOverlayWindowKind(overlayHost != null, overlayHost == null && Settings.canDrawOverlays(context))
        if (kind == ConfirmOverlayWindowKind.UNAVAILABLE) throw GatewayError(
            ErrorCode.E_PERM_MISSING, "悬浮窗权限未授予，带内确认不可用", "overlay", fallback = SafetyFallbacks.OVERLAY_PERMISSION_MISSING,
        )
        val appCtx = context.applicationContext ?: context
        val winCtx = if (kind == ConfirmOverlayWindowKind.ACCESSIBILITY_OVERLAY) overlayHost!! else context
        val winType = if (kind == ConfirmOverlayWindowKind.ACCESSIBILITY_OVERLAY)
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY else WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY

        val future = CompletableFuture<Boolean>()
        val approval = ApprovalChannelRecorder(future::complete)
        val cardShown = CompletableFuture<Unit>()
        val buttonsEnabled = CompletableFuture<Unit>()
        var cardTarget: ConfirmCardTarget? = null
        val vis = ConfirmOverlayVisibilityController()
        val main = Handler(Looper.getMainLooper())
        val wm = winCtx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val km = appCtx.getSystemService(KeyguardManager::class.java)
        val pm = appCtx.getSystemService(PowerManager::class.java)
        Log.i("GatewayApproval", "confirm overlay host=${if (overlayHost != null) "accessibility" else "application"} type=$winType")
        isAwaitingDecision = true

        var attachedView: LinearLayout? = null
        var activeFence: FrameFenceHandle? = null
        val terminalError = AtomicReference<Throwable?>(null)
        var lockReg = false; var lockActive = false

        fun readState(act: String? = null) = resolveConfirmOverlayDeviceState(km?.isKeyguardLocked, km?.isDeviceLocked, pm?.isInteractive, act)
        fun detachView(target: LinearLayout) {
            activeFence?.detach(); activeFence = null
            setButtonsEnabled(target, false); target.visibility = View.GONE; target.alpha = 0f
            try { wm.removeView(target); attachedView = null } catch (e1: Throwable) {
                try { wm.removeViewImmediate(target); attachedView = null } catch (e2: Throwable) { e2.addSuppressed(e1); throw e2 }
            }
        }

        lateinit var lockReceiver: BroadcastReceiver
        lateinit var lockSync: Runnable
        lateinit var syncLock: (ConfirmOverlayDeviceState, Boolean) -> Unit

        fun stopLockWatch() {
            lockActive = false; main.removeCallbacks(lockSync)
            if (lockReg) { lockReg = false; runCatching { appCtx.unregisterReceiver(lockReceiver) } }
        }
        fun failOnMain(err: Throwable) {
            terminalError.compareAndSet(null, err); stopLockWatch(); vis.close()
            attachedView?.let { runCatching { detachView(it) } }
            cardShown.completeExceptionally(err); buttonsEnabled.completeExceptionally(err); future.completeExceptionally(err)
        }

        fun buildCard(gen: Int, maxH: Int?): LinearLayout = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL; setBackgroundColor(CARD_BACKGROUND_COLOR); setPadding(48, 40, 48, 40)
            addView(TextView(context).apply { text = "⚠ Agent 请求执行危险操作"; setTextColor(Color.parseColor("#FFB74D")); textSize = 16f })
            val body = TextView(context).apply { text = actionDesc; setTextColor(Color.WHITE); textSize = 15f; setPadding(0, 16, 0, 24) }
            if (maxH != null && maxH > 0) {
                addView(
                    MaxHeightScrollView(context, maxH).apply {
                        isFillViewport = false; isVerticalScrollBarEnabled = true
                        addView(body, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
                    },
                    LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT),
                )
            } else addView(body)
            fun decBtn(label: String, allow: Boolean) = Button(context).apply {
                text = label; isEnabled = false
                setOnClickListener {
                    val live = readState()
                    if (!vis.canAcceptOverlayDecision(gen, live)) { if (live.shouldHideOverlay) syncLock(live, false); return@setOnClickListener }
                    approval.decide(ApprovalChannel.OVERLAY, allow)
                }
            }
            addView(LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                addView(decBtn("拒绝", false), LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
                addView(decBtn("允许本次", true), LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            })
        }

        fun attachCard(gen: Int) {
            val b = wm.currentWindowMetrics.bounds
            val layout = confirmOverlayWindowLayout(b.width(), b.height(), winCtx.resources.displayMetrics.density)
            val card = buildCard(gen, layout.maxBodyHeightPx)
            val fence = FrameFenceHandle(card)

            fun handleAction(act: ConfirmOverlayVisibilityController.Action, fromDraw: Boolean) {
                if (act is ConfirmOverlayVisibilityController.Action.NoOp) return
                val task = Runnable {
                    if (attachedView !== card || vis.currentGeneration() != gen) return@Runnable
                    val live = readState()
                    if (live.shouldHideOverlay) { syncLock(live, false); return@Runnable }
                    when (act) {
                        is ConfirmOverlayVisibilityController.Action.InitialFrameCommitted -> {
                            val o = IntArray(2).also(card::getLocationOnScreen)
                            cardTarget = ConfirmCardTarget(o[0], o[1], o[0] + card.width, o[1] + card.height, CARD_BACKGROUND_COLOR)
                            if (cardShown.complete(Unit)) { if (activeFence === fence) activeFence = null; fence.detach() }
                        }
                        is ConfirmOverlayVisibilityController.Action.EnableButtons -> if (vis.canAcceptOverlayDecision(gen, live)) {
                            setButtonsEnabled(card, true); if (activeFence === fence) activeFence = null; fence.detach()
                        }
                        else -> Unit
                    }
                }
                if (fromDraw) main.post(task) else task.run()
            }

            try {
                val preDraw = object : ViewTreeObserver.OnPreDrawListener {
                    override fun onPreDraw(): Boolean {
                        if (!vis.registerFrameCommit(gen)) return true
                        if (!card.isHardwareAccelerated) { fence.detach(); failOnMain(IllegalStateException("确认卡窗口未启用硬件加速，无法建立 frame commit fence")); return true }
                        val obs = card.viewTreeObserver
                        if (!obs.isAlive) { fence.detach(); failOnMain(IllegalStateException("确认卡 ViewTreeObserver 已失效")); return true }
                        try {
                            val cb = Runnable {
                                try {
                                    fence.commit = null
                                    if (vis.currentGeneration() != gen) return@Runnable
                                    val live = readState()
                                    if (live.shouldHideOverlay) { syncLock(live, false); return@Runnable }
                                    handleAction(vis.observeFrameCommitted(gen), fromDraw = false)
                                } catch (e: Throwable) { fence.detach(); failOnMain(e) }
                            }
                            fence.commit = cb; obs.registerFrameCommitCallback(cb); obs.removeOnPreDrawListener(this); fence.preDraw = null
                        } catch (e: Throwable) { fence.detach(); failOnMain(e) }
                        return true
                    }
                }
                val draw = ViewTreeObserver.OnDrawListener {
                    if (!fence.detached && vis.currentGeneration() == gen) handleAction(vis.observeDraw(gen), fromDraw = true)
                }
                fence.preDraw = preDraw; fence.draw = draw
                card.viewTreeObserver.addOnPreDrawListener(preDraw); card.viewTreeObserver.addOnDrawListener(draw)
                wm.addView(card, layoutParams(layout, winType))
                attachedView = card; activeFence = fence
            } catch (e: Throwable) { fence.detach(); throw e }
        }

        syncLock = { state, allowReattach ->
            when (val act = vis.onDeviceStateChanged(state, allowReattach)) {
                ConfirmOverlayVisibilityController.Action.FailLockedBeforeShown,
                is ConfirmOverlayVisibilityController.Action.DetachAndFailLocked -> failOnMain(lockedError())
                is ConfirmOverlayVisibilityController.Action.DetachForLock -> attachedView?.let {
                    try { detachView(it); Log.i("GatewayApproval", "confirm overlay hidden for lockscreen") } catch (e: Throwable) { failOnMain(e) }
                }
                is ConfirmOverlayVisibilityController.Action.ReattachAfterUnlock -> {
                    try { attachCard(act.generation); Log.i("GatewayApproval", "confirm overlay restored after unlock") } catch (e: Throwable) { failOnMain(e) }
                }
                else -> Unit
            }
        }
        lockReceiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, intent: Intent?) {
                val act = intent?.action
                if (!lockActive || vis.phase() == ConfirmOverlayVisibilityController.Phase.CLOSED || !isConfirmOverlayLockBroadcastAction(act)) return
                syncLock(readState(act), shouldAllowOverlayReattachOnBroadcast(act))
            }
        }
        lockSync = object : Runnable {
            override fun run() {
                if (!lockActive || vis.phase() == ConfirmOverlayVisibilityController.Phase.CLOSED) return
                syncLock(readState(), true)
                if (lockActive && vis.phase() != ConfirmOverlayVisibilityController.Phase.CLOSED) main.postDelayed(this, LOCK_POLL_MS)
            }
        }

        fun dismissBlocking(): GatewayError? {
            val done = CompletableFuture<Unit>()
            if (!main.post {
                    stopLockWatch(); vis.close()
                    val t = attachedView
                    if (t == null) { activeFence?.detach(); activeFence = null; isAwaitingDecision = false; done.complete(Unit) }
                    else try { detachView(t); isAwaitingDecision = false; done.complete(Unit) } catch (e: Throwable) { done.completeExceptionally(e) }
                }
            ) return mappedFailure("移除", IllegalStateException("主线程 Handler 已停止"))
            return try { done.get(2, TimeUnit.SECONDS); null }
            catch (e: InterruptedException) { Thread.currentThread().interrupt(); mappedFailure("移除", e) }
            catch (e: Throwable) { mappedFailure("移除", e) }
        }

        if (!main.post {
                try {
                    val filter = IntentFilter().apply { CONFIRM_OVERLAY_LOCK_BROADCAST_ACTIONS.forEach(::addAction) }
                    ContextCompat.registerReceiver(appCtx, lockReceiver, filter, CONFIRM_OVERLAY_LOCK_RECEIVER_FLAGS)
                    lockReg = true; lockActive = true; main.postDelayed(lockSync, LOCK_POLL_MS)
                    when (val act = vis.beginInitialAttach(readState())) {
                        is ConfirmOverlayVisibilityController.Action.AttachInitial -> attachCard(act.generation)
                        ConfirmOverlayVisibilityController.Action.FailLockedBeforeShown -> failOnMain(lockedError())
                        else -> Unit
                    }
                } catch (e: Throwable) { failOnMain(e) }
            }
        ) {
            val e = IllegalStateException("主线程 Handler 已停止")
            cardShown.completeExceptionally(e); buttonsEnabled.completeExceptionally(e); future.completeExceptionally(e)
        }

        var result: Boolean? = null; var failure: GatewayError? = null; var waiting = false; var notifId: String? = null
        try {
            cardShown.get(2, TimeUnit.SECONDS); terminalError.get()?.let { throw it }
            onShownBeforeButtonsEnabled(cardTarget); terminalError.get()?.let { throw it }
            if (!main.post {
                    syncLock(readState(), true)
                    if (vis.phase() != ConfirmOverlayVisibilityController.Phase.EVIDENCE_PENDING) {
                        buttonsEnabled.completeExceptionally(terminalError.get() ?: if (vis.isLocked()) lockedError() else IllegalStateException("确认卡已不存在"))
                    } else {
                        val act = vis.onEvidenceReady()
                        if (act is ConfirmOverlayVisibilityController.Action.EnableButtons) {
                            attachedView?.takeIf { vis.currentGeneration() == act.generation }?.let { card ->
                                setButtonsEnabled(card, true)
                                activeFence?.let { f -> activeFence = null; card.post { f.detach() } }
                            }
                        }
                        buttonsEnabled.complete(Unit)
                    }
                }
            ) throw IllegalStateException("主线程 Handler 已停止")
            buttonsEnabled.get(2, TimeUnit.SECONDS)
            notification?.let { req ->
                ConfirmApprovalArbiter.open(req.confirmationId, req.nonce) { approval.decide(ApprovalChannel.NOTIFICATION, it) }
                notifId = req.confirmationId
                runCatching {
                    ConfirmNotifier.post(
                        context, req.confirmationId, req.nonce, req.riskTier, req.action, req.target, req.targetPackage, req.preview,
                        timeoutMs = timeoutMs,
                    )
                }.onFailure { Log.w("GatewayApproval", "审批通知推送失败，仅保留悬浮卡：$it") }
            }
            waiting = true
            result = future.get(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (e: TimeoutException) {
            failure = if (waiting) GatewayError(ErrorCode.E_CONFIRM_TIMEOUT, "带内确认 ${timeoutMs / 1000}s 无人响应", "overlay", fallback = SafetyFallbacks.CONFIRM_TIMEOUT)
            else mappedFailure("显示或启用", e)
        } catch (e: ExecutionException) {
            failure = mappedFailure("显示", e)
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt(); failure = mappedFailure("等待", e)
        } catch (e: Throwable) {
            failure = if (e is GatewayError) e else mappedFailure("准备确认", e)
        }

        notifId?.let { id -> ConfirmApprovalArbiter.close(id); runCatching { ConfirmNotifier.cancel(context) } }
        dismissBlocking()?.let { dErr -> failure?.let(dErr::addSuppressed); throw dErr }
        isAwaitingDecision = false
        val observed = when {
            result == true -> TestConfirmationDecision.ALLOWED; result == false -> TestConfirmationDecision.DENIED
            failure?.code == ErrorCode.E_CONFIRM_TIMEOUT -> TestConfirmationDecision.TIMED_OUT; else -> null
        }
        observed?.let { d ->
            try { onDecisionObserved(d, approval.winner()) } catch (e: Throwable) { throw if (e is GatewayError) e else mappedFailure("记录确认状态", e) }
        }
        failure?.let { throw it }
        return result ?: throw mappedFailure("等待", IllegalStateException("确认结果为空"))
    }
}
