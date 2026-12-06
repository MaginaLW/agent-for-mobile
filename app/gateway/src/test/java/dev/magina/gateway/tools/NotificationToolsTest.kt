package dev.magina.gateway.tools

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.notification.NotificationAccessState
import dev.magina.gateway.notification.RawNotificationRecord
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

class NotificationToolsTest {
    private val aliases = mapOf("微信" to "com.tencent.mm", "支付宝" to "com.eg.android.AlipayGphone")
    private val resolvePackage: (String) -> String = { aliases[it] ?: it }
    private val isBlockedApp: (String?) -> Boolean = { it != null && it.startsWith("com.eg.android.AlipayGphone") }

    private fun raw(key: String, pkg: String, time: Long, title: String, text: String, hasActions: Boolean = false) =
        RawNotificationRecord(key, pkg, time, title, text, 1, false, hasActions, false)

    @Test
    fun `listNotifications blocks forbidden app, propagates channel errors, and filters self and blocked`() {
        var calls = 0
        val blocked = assertThrows(GatewayError::class.java) {
            NotificationTools.listNotifications(JSONObject().put("package", "支付宝"), resolvePackage, isBlockedApp, "dev.magina.gateway") {
                calls++; NotificationAccessState.CONNECTED to emptyList()
            }
        }
        assertEquals(ErrorCode.E_BLOCKED, blocked.code)
        assertEquals("safety", blocked.channel)
        assertEquals(0, calls)

        val down = assertThrows(GatewayError::class.java) {
            NotificationTools.listNotifications(JSONObject(), resolvePackage, isBlockedApp, "dev.magina.gateway") {
                NotificationAccessState.SERVICE_DISCONNECTED to emptyList()
            }
        }
        assertEquals(ErrorCode.E_CHANNEL_DOWN, down.code)
        assertEquals("notif", down.channel)

        val ok = NotificationTools.listNotifications(
            JSONObject().put("package", "微信").put("limit", 5), resolvePackage, isBlockedApp, "dev.magina.gateway",
        ) {
            NotificationAccessState.CONNECTED to listOf(
                raw("k-self", "dev.magina.gateway", 3000L, "自产通知", "应隔离"),
                raw("k-blocked", "com.eg.android.AlipayGphone", 2000L, "黑名单", "应过滤"),
                raw("k-mm", "com.tencent.mm", 1000L, "文件传输助手", "收到一条测试消息", hasActions = true),
            )
        }
        assertEquals(1, ok.getInt("count"))
        assertEquals(1, ok.getInt("self_excluded_count"))
        assertEquals(1, ok.getInt("blocked_filtered_count"))
        assertEquals("com.tencent.mm", ok.getString("filter_package"))
        val item = ok.getJSONArray("notifications").getJSONObject(0)
        assertEquals("文件传输助手", item.getString("title"))
        assertTrue(item.getBoolean("has_actions"))
        assertFalse(item.getBoolean("has_remote_input"))
    }

    @Test
    fun `manifest declares protected GatewayNotificationListenerService and preserves security boundaries`() {
        val manifest = generateSequence(File(requireNotNull(System.getProperty("user.dir"))).absoluteFile) { it.parentFile }
            .firstNotNullOf { d -> listOf(File(d, "gateway/src/main/AndroidManifest.xml"), File(d, "app/gateway/src/main/AndroidManifest.xml")).firstOrNull(File::isFile) }
        val doc = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }.newDocumentBuilder().parse(manifest)
        fun attr(n: org.w3c.dom.Node, name: String) = n.attributes.getNamedItemNS(ANDROID_NS, name)?.nodeValue

        val perms = doc.getElementsByTagName("uses-permission").let { ns -> (0 until ns.length).map { attr(ns.item(it), "name") }.toSet() }
        assertFalse("android.permission.QUERY_ALL_PACKAGES" in perms)
        assertFalse("android.permission.USE_FULL_SCREEN_INTENT" in perms)

        val receivers = doc.getElementsByTagName("receiver")
        val confirm = (0 until receivers.length).map { receivers.item(it) }.firstOrNull { attr(it, "name") == ".overlay.ConfirmDecisionReceiver" }
        assertNotNull(confirm)
        assertEquals("false", attr(confirm!!, "exported"))

        val services = doc.getElementsByTagName("service")
        val notif = (0 until services.length).map { services.item(it) }.firstOrNull { attr(it, "name") == ".notification.GatewayNotificationListenerService" }
        assertNotNull(notif)
        assertEquals("true", attr(notif!!, "exported"))
        assertEquals("执行网关通知读取", attr(notif, "label"))
        assertEquals("android.permission.BIND_NOTIFICATION_LISTENER_SERVICE", attr(notif, "permission"))

        val actions = (0 until notif.childNodes.length).map { notif.childNodes.item(it) }
            .filter { it.nodeName == "intent-filter" }
            .flatMap { f -> (0 until f.childNodes.length).map { f.childNodes.item(it) } }
            .filter { it.nodeName == "action" }
            .mapNotNull { attr(it, "name") }
        assertTrue("android.service.notification.NotificationListenerService" in actions)
    }

    private companion object {
        const val ANDROID_NS = "http://schemas.android.com/apk/res/android"
    }
}
