package dev.magina.gateway.tools

import dev.magina.gateway.Gateway
import dev.magina.gateway.notification.GatewayNotificationListenerService
import dev.magina.gateway.notification.NotificationAccessState
import dev.magina.gateway.notification.NotificationSnapshotPolicy
import dev.magina.gateway.notification.RawNotificationRecord
import org.json.JSONObject

/** L3 通知只读通道工具（隔离网关自身与黑名单通知）。 */
object NotificationTools {
    fun listNotifications(args: JSONObject): JSONObject = listNotifications(
        args, Gateway.skills::resolvePackage, Gateway.skills::isBlockedApp, Gateway.appContext.packageName,
    ) { GatewayNotificationListenerService.readActiveSnapshot(Gateway.appContext) }

    internal fun listNotifications(
        args: JSONObject,
        resolvePackage: (String) -> String,
        isBlockedApp: (String?) -> Boolean,
        selfPackageName: String,
        snapshotReader: () -> Pair<NotificationAccessState, List<RawNotificationRecord>>,
    ): JSONObject {
        val query = NotificationSnapshotPolicy.parseQuery(args, resolvePackage, isBlockedApp)
        val (state, records) = snapshotReader()
        return NotificationSnapshotPolicy.evaluate(state, records, query, selfPackageName, isBlockedApp)
    }
}
