package dev.magina.gateway.mcp

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class McpServerTest {

    @Test
    fun `transport timeouts, reuseAddress, error redaction, protocol negotiation, Origin allowlist, and isError mapping hold`() {
        assertTrue(McpTransportPolicy.CONNECTION_IDLE_TIMEOUT_SECONDS >= 180)
        assertTrue(McpTransportPolicy.REUSE_ADDRESS)

        val secret = "bearer-" + "01234567".repeat(4)
        val err = IllegalStateException("leak $secret in exception message")
        val withInt = McpTransportPolicy.internalErrorJsonRpc(42, err)
        assertEquals("2.0", withInt.getString("jsonrpc"))
        assertEquals(42, withInt.getInt("id"))
        assertEquals(-32603, withInt.getJSONObject("error").getInt("code"))
        assertEquals("internal server error: IllegalStateException", withInt.getJSONObject("error").getString("message"))
        assertFalse(withInt.toString().contains(secret))
        assertEquals(JSONObject.NULL, McpTransportPolicy.internalErrorJsonRpc(null, err).get("id"))
        assertEquals("req-1", McpTransportPolicy.internalErrorJsonRpc("req-1", err).getString("id"))

        val ver = McpTransportPolicy.SUPPORTED_PROTOCOL_VERSION
        for (proposed in listOf("2099-12-31", ver, null)) {
            assertEquals(ver, McpTransportPolicy.negotiateProtocolVersion(proposed))
        }
        assertTrue(McpTransportPolicy.acceptsProtocolVersion("initialize", "2099-12-31"))
        assertTrue(McpTransportPolicy.acceptsProtocolVersion("tools/list", null))
        assertTrue(McpTransportPolicy.acceptsProtocolVersion("tools/list", ver))
        assertFalse(McpTransportPolicy.acceptsProtocolVersion("tools/list", "2025-06-18"))
        assertFalse(McpTransportPolicy.acceptsProtocolVersion("notifications/initialized", ""))

        for (ok in listOf(null, "http://localhost", "https://localhost:8443", "http://127.0.0.1:3000", "http://127.42.7.9", "http://[::1]:3000")) {
            assertTrue("应放行 $ok", McpTransportPolicy.acceptsOrigin(ok))
        }
        for (bad in listOf("null", "https://example.com", "http://localhost.example.com", "file://localhost/tmp", "http://user@localhost", "http://localhost/path")) {
            assertFalse("应拒绝 $bad", McpTransportPolicy.acceptsOrigin(bad))
        }

        assertFalse(McpTransportPolicy.toolResultIsError(JSONObject().put("ok", true)))
        for (bad in listOf(JSONObject().put("ok", false), JSONObject().put("ok", "true"), JSONObject().put("ok", 1), JSONObject())) {
            assertTrue(McpTransportPolicy.toolResultIsError(bad))
        }
    }
}
