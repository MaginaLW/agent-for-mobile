package dev.magina.gateway.tools

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 分享终态判定的判据。
 *
 * 为什么只测纯函数不测 [IntentTools.share]：本模块单测环境没有 Robolectric，
 * `Intent`/`Context`/`ComponentName` 一被调用就抛 "not mocked"，所以判据只能挂在
 * 不碰 Android 类型的纯逻辑上。这也是 `resolveShareOutcome` 被抽出来的唯一理由——
 * **判据要挂在能被机械验证的东西上**；把断言写成"源码里有 throw"等于没覆盖。
 */
class ShareOutcomeTest {

    @Test
    fun `直达组件验不上前台判定为假成功`() {
        val outcome = resolveShareOutcome(ShareChannel.DIRECT_COMPONENT, "com.tencent.mm", false)

        assertTrue("验过且没验上必须 fail-closed", outcome.verifyFailed)
        assertEquals(false, outcome.foregroundVerified)
    }

    @Test
    fun `package 定向验不上前台判定为假成功`() {
        val outcome = resolveShareOutcome(ShareChannel.PACKAGE, "com.tencent.mm", false)

        assertTrue(outcome.verifyFailed)
    }

    @Test
    fun `两条定向通道验上前台即通过`() {
        for (channel in listOf(ShareChannel.DIRECT_COMPONENT, ShareChannel.PACKAGE)) {
            val outcome = resolveShareOutcome(channel, "com.tencent.mm", true)

            assertFalse("$channel 验上了不该判失败", outcome.verifyFailed)
            assertEquals(true, outcome.foregroundVerified)
            assertEquals("com.tencent.mm", outcome.target)
        }
    }

    /**
     * `null` 是「不可验」不是「验失败」。系统面板没有已知目标包，前台无从验起；
     * 把不可验当成验失败会把一条本来正常的路径判死，方向恰好与 fail-closed 相反
     * ——它不是更安全，是**诬告**（同 OCR 链上 `Unverified` 与 `Mismatch` 必须分开的道理）。
     */
    @Test
    fun `系统面板不可验时如实报 null 且不判失败`() {
        val outcome = resolveShareOutcome(ShareChannel.CHOOSER, "", null)

        assertFalse(outcome.verifyFailed)
        assertEquals(null, outcome.foregroundVerified)
    }

    /** 系统面板整体豁免于前台判据：即便传入 false 也不判失败，因为它压根没有已知目标可验。 */
    @Test
    fun `系统面板豁免于前台判据`() {
        val outcome = resolveShareOutcome(ShareChannel.CHOOSER, "", false)

        assertFalse(outcome.verifyFailed)
    }

    /** `wireName` 会进结果 JSON 的 `channel` 字段，是对外契约，改动等于改契约。 */
    @Test
    fun `通道名是对外契约不得随枚举改名漂移`() {
        assertEquals("direct_component", ShareChannel.DIRECT_COMPONENT.wireName)
        assertEquals("package", ShareChannel.PACKAGE.wireName)
        assertEquals("chooser", ShareChannel.CHOOSER.wireName)
        assertEquals(3, ShareChannel.entries.size)
    }

    @Test
    fun `finishShareResult 在白名单为空时返回 package 范围并按实测保留 landed_activity`() {
        val withActivity = finishShareResult(
            channel = ShareChannel.PACKAGE,
            target = "com.tencent.mm",
            foregroundVerified = true,
            acceptableActivities = emptyList(),
            actualPackage = "com.tencent.mm",
            actualActivity = " com.tencent.mm.ui.transmit.SelectConversationUI ",
        )
        assertTrue(withActivity.getBoolean("shared"))
        assertEquals("package", withActivity.getString("channel"))
        assertEquals("com.tencent.mm", withActivity.getString("target"))
        assertTrue(withActivity.getBoolean("foreground_verified"))
        assertEquals("package", withActivity.getString("verification_scope"))
        assertEquals("com.tencent.mm.ui.transmit.SelectConversationUI", withActivity.getString("landed_activity"))

        val blankActivity = finishShareResult(
            channel = ShareChannel.DIRECT_COMPONENT,
            target = "com.tencent.mm",
            foregroundVerified = true,
            acceptableActivities = emptyList(),
            actualPackage = "com.tencent.mm",
            actualActivity = "   ",
        )
        assertEquals("direct_component", blankActivity.getString("channel"))
        assertEquals("package", blankActivity.getString("verification_scope"))
        assertTrue(blankActivity.isNull("landed_activity"))
    }

    @Test
    fun `finishShareResult 在白名单非空时返回 activity 范围与精确 landed_activity`() {
        val landing = "com.tencent.mm.ui.transmit.MsgRetransmitUI"
        val result = finishShareResult(
            channel = ShareChannel.DIRECT_COMPONENT,
            target = "com.tencent.mm",
            foregroundVerified = true,
            acceptableActivities = listOf(landing),
            actualPackage = "com.tencent.mm",
            actualActivity = landing,
        )

        assertEquals("activity", result.getString("verification_scope"))
        assertEquals(landing, result.getString("landed_activity"))
    }

    @Test
    fun `finishShareResult 在 CHOOSER 通道即使传入 actualActivity 也返回双 null`() {
        val result = finishShareResult(
            channel = ShareChannel.CHOOSER,
            target = "",
            foregroundVerified = null,
            acceptableActivities = listOf("com.tencent.mm.ui.tools.ShareImgUI"),
            actualPackage = "com.android.intentresolver",
            actualActivity = "com.android.intentresolver.ChooserActivity",
        )

        assertTrue(result.getBoolean("shared"))
        assertEquals("chooser", result.getString("channel"))
        assertTrue(result.isNull("foreground_verified"))
        assertTrue(result.isNull("verification_scope"))
        assertTrue(result.isNull("landed_activity"))
    }

    @Test
    fun `finishShareResult 验不上前台时抛 E_VERIFY_FAIL 并附带诊断载荷与 appfilter 兜底`() {
        val blockerErr = assertThrows(GatewayError::class.java) {
            finishShareResult(
                channel = ShareChannel.DIRECT_COMPONENT,
                target = "com.tencent.mm",
                foregroundVerified = false,
                acceptableActivities = listOf("com.tencent.mm.ui.tools.ShareImgUI"),
                actualPackage = "com.vivo.appfilter",
                actualActivity = "com.vivo.appfilter.InterceptActivity",
            )
        }
        assertEquals(ErrorCode.E_VERIFY_FAIL, blockerErr.code)
        assertEquals("intent", blockerErr.channel)
        assertFalse(blockerErr.retryable)
        assertTrue(blockerErr.message.orEmpty().contains("3000ms"))
        assertTrue(blockerErr.message.orEmpty().contains("ShareImgUI"))
        assertTrue(blockerErr.message.orEmpty().contains("com.vivo.appfilter/com.vivo.appfilter.InterceptActivity"))
        assertEquals(
            "前台停在系统拦截弹窗（com.vivo.appfilter），立即停下交现场用户处理弹窗，严禁绕过或重试",
            blockerErr.fallback,
        )
        assertFalse(blockerErr.fallback.contains("app_launch"))
        assertEquals("com.tencent.mm", blockerErr.extra?.getString("expect_package"))
        assertEquals("com.vivo.appfilter", blockerErr.extra?.getString("actual_package"))
        assertEquals("com.vivo.appfilter.InterceptActivity", blockerErr.extra?.getString("actual_activity"))
        assertEquals("activity", blockerErr.extra?.getString("verification_scope"))

        val genericErr = assertThrows(GatewayError::class.java) {
            finishShareResult(
                channel = ShareChannel.PACKAGE,
                target = "com.tencent.mm",
                foregroundVerified = false,
                acceptableActivities = emptyList(),
                actualPackage = "",
                actualActivity = null,
            )
        }
        assertEquals("app_launch(com.tencent.mm) 后按技能包页面地图走 UI 导航", genericErr.fallback)
        assertEquals("com.tencent.mm", genericErr.extra?.getString("expect_package"))
        assertTrue(genericErr.extra?.isNull("actual_package") == true)
        assertTrue(genericErr.extra?.isNull("actual_activity") == true)
        assertEquals("package", genericErr.extra?.getString("verification_scope"))
    }

    @Test
    fun `finishShareResult 落地后读回包名已漂移时必须 fail-closed`() {
        val appfilterDrift = assertThrows(GatewayError::class.java) {
            finishShareResult(
                channel = ShareChannel.DIRECT_COMPONENT,
                target = "com.tencent.mm",
                foregroundVerified = true,
                acceptableActivities = listOf("com.tencent.mm.ui.tools.ShareImgUI"),
                actualPackage = "com.vivo.appfilter",
                actualActivity = "com.vivo.appfilter.InterceptActivity",
            )
        }
        assertEquals(ErrorCode.E_VERIFY_FAIL, appfilterDrift.code)
        assertEquals("com.tencent.mm", appfilterDrift.extra?.getString("expect_package"))
        assertEquals("com.vivo.appfilter", appfilterDrift.extra?.getString("actual_package"))
        assertEquals("com.vivo.appfilter.InterceptActivity", appfilterDrift.extra?.getString("actual_activity"))
        assertEquals("activity", appfilterDrift.extra?.getString("verification_scope"))
        assertFalse(appfilterDrift.fallback.contains("app_launch"))

        val launcherDrift = assertThrows(GatewayError::class.java) {
            finishShareResult(
                channel = ShareChannel.PACKAGE,
                target = "com.tencent.mm",
                foregroundVerified = true,
                acceptableActivities = emptyList(),
                actualPackage = "com.android.launcher",
                actualActivity = "com.android.launcher.Launcher",
            )
        }
        assertEquals(ErrorCode.E_VERIFY_FAIL, launcherDrift.code)
        assertEquals("com.tencent.mm", launcherDrift.extra?.getString("expect_package"))
        assertEquals("com.android.launcher", launcherDrift.extra?.getString("actual_package"))
        assertEquals("com.android.launcher.Launcher", launcherDrift.extra?.getString("actual_activity"))
        assertEquals("package", launcherDrift.extra?.getString("verification_scope"))
    }
}
