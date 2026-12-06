package dev.magina.gateway.notification

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationSnapshotPolicyTest {
    private val aliases = mapOf("微信" to "com.tencent.mm", "支付宝" to "com.eg.android.AlipayGphone")
    private val blockedPrefixes = listOf("com.eg.android.AlipayGphone", "com.cmbchina.")
    private val resolvePkg: (String) -> String = { aliases[it] ?: it }
    private val isBlocked: (String?) -> Boolean = { pkg -> pkg != null && blockedPrefixes.any(pkg::startsWith) }

    private fun raw(key: String, pkg: String, time: Long, title: String? = "t", text: String? = "x", vis: Int = 1, ongoing: Boolean = false) =
        RawNotificationRecord(key, pkg, time, title, text, vis, ongoing, hasActions = false, hasRemoteInput = false)

    private fun expectErr(code: ErrorCode, block: () -> Unit): GatewayError {
        try { block() } catch (e: GatewayError) { assertEquals(code, e.code); return e }
        error("expected $code")
    }

    @Test
    fun `parseQuery validates schema, resolves aliases, enforces limit bounds, and blocks blacklisted apps`() {
        val def = NotificationSnapshotPolicy.parseQuery(JSONObject(), resolvePkg, isBlocked)
        assertNull(def.targetPackage); assertEquals(20, def.limit)
        assertEquals(NotificationListQuery(null, 1), NotificationSnapshotPolicy.parseQuery(JSONObject().put("package", "   ").put("limit", 1), resolvePkg, isBlocked))
        assertEquals(NotificationListQuery("com.tencent.mm", 50), NotificationSnapshotPolicy.parseQuery(JSONObject().put("package", " 微信 ").put("limit", 50), resolvePkg, isBlocked))

        assertEquals("notif", expectErr(ErrorCode.E_INVALID_ARG) { NotificationSnapshotPolicy.parseQuery(JSONObject().put("unexpected", true), resolvePkg, isBlocked) }.channel)
        for (badPkg in listOf<Any>(123, true, JSONObject().put("a", 1))) {
            assertFalse(expectErr(ErrorCode.E_INVALID_ARG) { NotificationSnapshotPolicy.parseQuery(JSONObject().put("package", badPkg), resolvePkg, isBlocked) }.retryable)
        }
        for (badLim in listOf<Any>(0, -1, 51, true, "20", 20.5, 20.0)) {
            assertFalse(expectErr(ErrorCode.E_INVALID_ARG) { NotificationSnapshotPolicy.parseQuery(JSONObject().put("limit", badLim), resolvePkg, isBlocked) }.retryable)
        }
        for (blk in listOf("支付宝", "com.eg.android.AlipayGphone", "com.cmbchina.pb")) {
            val e = expectErr(ErrorCode.E_BLOCKED) { NotificationSnapshotPolicy.parseQuery(JSONObject().put("package", blk), resolvePkg, isBlocked) }
            assertEquals("safety", e.channel); assertTrue(e.message!!.contains("敏感黑名单"))
        }
    }

    @Test
    fun `evaluate maps permission or channel errors without fabricating empty lists and isolates self and blocked notifications`() {
        val q = NotificationListQuery(null, 20)
        for (st in listOf(NotificationAccessState.PERMISSION_MISSING, NotificationAccessState.QUERY_FAILED_SECURITY)) {
            assertEquals("notif", expectErr(ErrorCode.E_PERM_MISSING) { NotificationSnapshotPolicy.evaluate(st, emptyList(), q, "dev.magina.gateway", isBlocked) }.channel)
        }
        for (st in listOf(NotificationAccessState.SERVICE_DISCONNECTED, NotificationAccessState.QUERY_FAILED_ERROR)) {
            assertEquals("notif", expectErr(ErrorCode.E_CHANNEL_DOWN) { NotificationSnapshotPolicy.evaluate(st, emptyList(), q, "dev.magina.gateway", isBlocked) }.channel)
        }

        val empty = NotificationSnapshotPolicy.evaluate(NotificationAccessState.CONNECTED, emptyList(), q, "dev.magina.gateway", isBlocked)
        assertEquals(0, empty.getInt("count")); assertEquals("connected", empty.getString("channel_state")); assertEquals(JSONObject.NULL, empty.get("filter_package"))

        val records = listOf(
            raw("self-1", "dev.magina.gateway", 9000L, "危险动作确认", "一次性确认码不得泄露"),
            raw("blk-1", "com.eg.android.AlipayGphone", 8500L, "收款提醒", "100.00 元"),
            raw("tie-a", "com.tencent.mm", 5000L, "张三\n 发来消息", "晚上\t吃饭"),
            raw("tie-b", "com.tencent.mm", 5000L, "私密锁屏", "不得露出", vis = VISIBILITY_SECRET, ongoing = true),
            raw("empty", "com.xingin.xhs", 7000L, "  \n ", null),
            raw("long", "com.tencent.mm", 6000L, "标题 " + "A".repeat(130), "正文\n\t多行   " + "B".repeat(260)),
        )
        val full = NotificationSnapshotPolicy.evaluate(NotificationAccessState.CONNECTED, records, NotificationListQuery(null, 3), "dev.magina.gateway", isBlocked)
        assertEquals(listOf(6, 1, 1, 4, 3), listOf(full.getInt("total_active"), full.getInt("self_excluded_count"), full.getInt("blocked_filtered_count"), full.getInt("matched_count"), full.getInt("count")))
        assertTrue(full.getBoolean("truncated"))
        val items = full.getJSONArray("notifications")
        val first = items.getJSONObject(0)
        assertEquals("content_unavailable", first.getString("redaction_reason"))
        assertTrue(first.getBoolean("content_redacted") && Regex("^n-[0-9a-f]{12}$").matches(first.getString("id")))
        val second = items.getJSONObject(1)
        assertEquals(120, second.getString("title").length); assertEquals(240, second.getString("text").length)
        assertFalse(second.getString("text").contains("\n") || second.getString("text").contains("\t"))

        // 同时间戳按 id 升序 + VISIBILITY_SECRET 脱敏 + 显式查自包也不泄露
        val mm = NotificationSnapshotPolicy.evaluate(NotificationAccessState.CONNECTED, records, NotificationListQuery("com.tencent.mm", 20), "dev.magina.gateway", isBlocked).getJSONArray("notifications")
        assertTrue(mm.getJSONObject(1).getString("id") < mm.getJSONObject(2).getString("id"))
        val secretItem = (0 until mm.length()).map(mm::getJSONObject).first { it.getBoolean("ongoing") }
        assertTrue(secretItem.getBoolean("content_redacted") && secretItem.getString("redaction_reason") == "secret_visibility" && secretItem.getString("title").isEmpty())

        val selfOnly = NotificationSnapshotPolicy.evaluate(NotificationAccessState.CONNECTED, listOf(records[0]), NotificationListQuery("dev.magina.gateway", 20), "dev.magina.gateway", isBlocked)
        assertEquals(0, selfOnly.getInt("count")); assertEquals(1, selfOnly.getInt("self_excluded_count"))

        // 真实 safety.json 新增的 2FA / SteamGuard 禁区前缀同样在通知过滤与显式查询中被拦截
        val cursor: java.io.File? = java.io.File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        val safetyFile = generateSequence(cursor) { it.parentFile }
            .flatMap { sequenceOf(java.io.File(it, "gateway/src/main/assets/skillpack/safety.json"), java.io.File(it, "app/gateway/src/main/assets/skillpack/safety.json")) }
            .first(java.io.File::isFile)
        val blockedArr = JSONObject(safetyFile.readText()).getJSONArray("blocked_app_prefixes")
        val realPrefixes = (0 until blockedArr.length()).map { blockedArr.getString(it) }
        val realBlocked: (String?) -> Boolean = { pkg -> pkg != null && realPrefixes.any(pkg::startsWith) }
        for (pkg in listOf("com.google.android.apps.authenticator2", "com.valvesoftware.android.steam.community")) {
            assertEquals("safety", expectErr(ErrorCode.E_BLOCKED) {
                NotificationSnapshotPolicy.parseQuery(JSONObject().put("package", pkg), resolvePkg, realBlocked)
            }.channel)
        }
        val filtered = NotificationSnapshotPolicy.evaluate(
            NotificationAccessState.CONNECTED,
            listOf(
                raw("auth-1", "com.google.android.apps.authenticator2", 9001L, "验证码", "123456"),
                raw("steam-1", "com.valvesoftware.android.steam.community", 9002L, "Steam Guard", "654321"),
                raw("ok-1", "com.netease.cloudmusic", 9003L, "网易云音乐", "推荐歌单"),
            ),
            NotificationListQuery(null, 20),
            "dev.magina.gateway",
            realBlocked,
        )
        assertEquals(2, filtered.getInt("blocked_filtered_count"))
        assertEquals(1, filtered.getInt("count"))
        assertEquals("com.netease.cloudmusic", filtered.getJSONArray("notifications").getJSONObject(0).getString("package"))
    }
}
