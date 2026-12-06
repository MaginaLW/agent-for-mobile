package dev.magina.gateway.overlay

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Log
import dev.magina.gateway.core.ApprovalOutcome
import dev.magina.gateway.core.ConfirmApprovalArbiter
import dev.magina.gateway.core.ConfirmNotificationContent
import dev.magina.gateway.core.RiskTier

/** 与确认卡并行显示的证据/拒绝通知请求（nonce 仅进进程内存与 PendingIntent extras）。 */
data class ConfirmNotificationRequest(
    val confirmationId: String,
    val nonce: String,
    val riskTier: RiskTier,
    val action: String,
    val target: String,
    val targetPackage: String,
    val preview: String?,
)

/** 通知允许暴露的操作面：仅拒绝与查看详情，绝不提供批准能力。 */
internal enum class ConfirmNotificationAction { DENY, DETAILS }

internal fun confirmNotificationActions(): List<ConfirmNotificationAction> =
    listOf(ConfirmNotificationAction.DENY, ConfirmNotificationAction.DETAILS)

internal data class ConfirmNotificationPendingIntentSpec(val requestCode: Int, val dataUri: String, val flags: Int)

internal fun confirmNotificationPendingIntentSpec(
    confirmationId: String,
    action: ConfirmNotificationAction,
): ConfirmNotificationPendingIntentSpec {
    val actionName = if (action == ConfirmNotificationAction.DENY) "deny" else "details"
    val hexId = confirmationId.map { "%04x".format(it.code) }.joinToString("")
    return ConfirmNotificationPendingIntentSpec(
        requestCode = if (action == ConfirmNotificationAction.DENY) REQUEST_DENY else REQUEST_DETAILS,
        dataUri = "gateway-confirmation://notification/$actionName/$hexId",
        flags = PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT,
    )
}

/** 通知只能拒绝，不得批准；allowed=true 一律 fail-closed 返回 null。 */
internal fun decideFromNotification(confirmationId: String, nonce: String, allowed: Boolean): ApprovalOutcome? =
    if (allowed) null else ConfirmApprovalArbiter.decide(confirmationId, nonce, allowed = false)

/** 通知栏拒绝回执接收器（Manifest exported=false，仅接受本进程显式广播）。 */
class ConfirmDecisionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ConfirmNotifier.ACTION_DECIDE || !intent.hasExtra(ConfirmNotifier.EXTRA_ALLOWED)) return
        val confirmationId = intent.getStringExtra(ConfirmNotifier.EXTRA_CONFIRMATION_ID).orEmpty()
        val nonce = intent.getStringExtra(ConfirmNotifier.EXTRA_NONCE).orEmpty()
        if (confirmationId.isEmpty() || nonce.isEmpty()) return
        val outcome = decideFromNotification(confirmationId, nonce, intent.getBooleanExtra(ConfirmNotifier.EXTRA_ALLOWED, false))
        if (outcome == null) {
            Log.w(TAG, "rejected unsupported notification allow id=$confirmationId")
            return
        }
        if (outcome == ApprovalOutcome.ACCEPTED) ConfirmNotifier.cancel(context)
        Log.i(TAG, "approval decision id=$confirmationId outcome=$outcome")
    }

    private companion object { const val TAG = "GatewayApproval" }
}

/** 危险动作证据通知：锁屏 VISIBILITY_PRIVATE 仅展示脱敏摘要，超时自动收起，仅含拒绝与详情入口。 */
object ConfirmNotifier {
    const val CHANNEL_ID = "gateway-approval"
    const val NOTIFICATION_ID = 0x9001
    const val ACTION_DECIDE = "dev.magina.gateway.APPROVAL_DECISION"
    const val EXTRA_CONFIRMATION_ID = "confirmation_id"
    const val EXTRA_NONCE = "nonce"
    const val EXTRA_ALLOWED = "allowed"
    private const val TIMEOUT_SLACK_MS = 15_000L

    fun ensureChannel(context: Context) {
        val mgr = context.getSystemService(NotificationManager::class.java) ?: return
        mgr.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "危险操作确认提醒", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Agent 请求执行危险操作时推送；可拒绝或查看证据，批准仅限屏幕确认卡"
                setShowBadge(true)
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            },
        )
    }

    fun post(
        context: Context,
        confirmationId: String,
        nonce: String,
        tier: RiskTier,
        action: String,
        target: String,
        targetPackage: String,
        preview: String?,
        timeoutMs: Long,
    ) {
        ensureChannel(context)
        val mgr = context.getSystemService(NotificationManager::class.java) ?: return
        val publicLine = ConfirmNotificationContent.publicLine(tier, action, target)
        val publicVersion = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle(ConfirmNotificationContent.TITLE)
            .setContentText(publicLine)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .build()

        val builder = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle(ConfirmNotificationContent.TITLE)
            .setContentText(publicLine)
            .setStyle(Notification.BigTextStyle().bigText(ConfirmNotificationContent.expandedText(tier, target, preview)))
            .setAutoCancel(false)
            .setTimeoutAfter(timeoutMs + TIMEOUT_SLACK_MS)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(publicVersion)

        confirmNotificationActions().forEach { act ->
            builder.addAction(
                when (act) {
                    ConfirmNotificationAction.DENY -> Notification.Action.Builder(null, "拒绝", denyIntent(context, confirmationId, nonce)).build()
                    ConfirmNotificationAction.DETAILS -> detailsAction(context, confirmationId)
                },
            )
        }
        mgr.notify(NOTIFICATION_ID, builder.build())
    }

    fun cancel(context: Context) {
        context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
    }

    private fun detailsAction(context: Context, confirmationId: String): Notification.Action {
        val spec = confirmNotificationPendingIntentSpec(confirmationId, ConfirmNotificationAction.DETAILS)
        val open = Intent(Intent.ACTION_MAIN)
            .setClassName(context.packageName, "${context.packageName}.MainActivity")
            .setData(Uri.parse(spec.dataUri))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return Notification.Action.Builder(
            null, "查看全部证据",
            PendingIntent.getActivity(context, spec.requestCode, open, spec.flags),
        ).build()
    }

    internal fun denyIntent(context: Context, confirmationId: String, nonce: String): PendingIntent {
        val spec = confirmNotificationPendingIntentSpec(confirmationId, ConfirmNotificationAction.DENY)
        val intent = Intent(ACTION_DECIDE)
            .setClassName(context.packageName, ConfirmDecisionReceiver::class.java.name)
            .setPackage(context.packageName)
            .setData(Uri.parse(spec.dataUri))
            .putExtra(EXTRA_CONFIRMATION_ID, confirmationId)
            .putExtra(EXTRA_NONCE, nonce)
            .putExtra(EXTRA_ALLOWED, false)
        return PendingIntent.getBroadcast(context, spec.requestCode, intent, spec.flags)
    }
}

private const val REQUEST_DENY = 0x9102
private const val REQUEST_DETAILS = 0x9103
