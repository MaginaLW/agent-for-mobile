package dev.magina.gateway.mcp

import dev.magina.gateway.core.Level
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReleaseMacroToolCatalogTest {
    @Test
    fun `release catalog excludes debug tools and removed stubs while preserving notifications_list security boundary`() {
        val listJson = ToolRegistry.listToolsJson().toString()
        listOf("macro_run", "p0_probe_region_state", "ime_editor_info", "app_stop", "notification_reply", "ui_diff").forEach { hidden ->
            assertFalse("release 不应发布 $hidden", ToolRegistry.tools.any { it.name == hidden })
            assertFalse("tools/list 不应含 $hidden", listJson.contains("\"$hidden\""))
        }

        val notif = requireNotNull(ToolRegistry.tools.firstOrNull { it.name == "notifications_list" })
        assertEquals(Level.R, notif.level)
        assertEquals("notif", ToolRegistry.channelOf("notifications_list"))
        assertFalse("notifications_list" in ToolRegistry.BLOCKED_APP_ALLOWED)
        val names = (0 until ToolRegistry.listToolsJson().length()).map { ToolRegistry.listToolsJson().getJSONObject(it).getString("name") }
        assertTrue("notifications_list" in names)
    }
}
