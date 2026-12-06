package dev.magina.gateway.mcp

import android.util.Log
import dev.magina.gateway.BuildConfig
import dev.magina.gateway.core.BearerAuthGuard
import io.ktor.http.ContentType
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.call
import io.ktor.server.cio.CIO
import io.ktor.server.engine.ApplicationEngine
import io.ktor.server.engine.embeddedServer
import io.ktor.server.request.header
import io.ktor.server.request.receiveText
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.URI

/** MCP 2025-03-26 无状态 HTTP 边界策略（纯 Kotlin，供 JVM 单测）。 */
internal object McpTransportPolicy {
    const val SUPPORTED_PROTOCOL_VERSION = "2025-03-26"
    const val CONNECTION_IDLE_TIMEOUT_SECONDS = 180
    const val REUSE_ADDRESS = true

    fun internalErrorJsonRpc(id: Any?, error: Throwable): JSONObject = JSONObject()
        .put("jsonrpc", "2.0").put("id", id ?: JSONObject.NULL)
        .put("error", JSONObject().put("code", -32603).put("message", "internal server error: ${error.javaClass.simpleName}"))

    fun negotiateProtocolVersion(requestedVersion: String?): String =
        if (requestedVersion == SUPPORTED_PROTOCOL_VERSION) requestedVersion else SUPPORTED_PROTOCOL_VERSION

    fun acceptsProtocolVersion(method: String, headerVersion: String?): Boolean =
        method == "initialize" || headerVersion == null || headerVersion == SUPPORTED_PROTOCOL_VERSION

    fun acceptsOrigin(origin: String?): Boolean {
        if (origin == null) return true
        val uri = runCatching { URI(origin) }.getOrNull() ?: return false
        if (uri.scheme?.lowercase() !in setOf("http", "https")) return false
        if (uri.rawUserInfo != null || !uri.rawPath.isNullOrEmpty() || uri.rawQuery != null || uri.rawFragment != null) return false
        if (uri.port !in -1..65535) return false
        val host = uri.host?.removePrefix("[")?.removeSuffix("]")?.lowercase()?.trimEnd('.') ?: return false
        return host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" || isIpv4Loopback(host)
    }

    fun toolResultIsError(envelope: JSONObject): Boolean = envelope.opt("ok") != true

    private fun isIpv4Loopback(host: String): Boolean {
        val p = host.split('.')
        return p.size == 4 && p[0] == "127" && p.all { it.isNotEmpty() && it.all(Char::isDigit) && it.toIntOrNull() in 0..255 }
    }
}

/** MCP Streamable HTTP server（仅绑 127.0.0.1，单响应无状态模式）。 */
object McpServer {
    private var engine: ApplicationEngine? = null
    val running: Boolean get() = engine != null

    fun start(port: Int, token: String) {
        if (engine != null) return
        val guard = BearerAuthGuard(token)
        engine = embeddedServer(CIO, port = port, host = "127.0.0.1", configure = {
            connectionIdleTimeoutSeconds = McpTransportPolicy.CONNECTION_IDLE_TIMEOUT_SECONDS
            reuseAddress = McpTransportPolicy.REUSE_ADDRESS
        }) {
            routing {
                get("/health") { if (acceptOriginOrRespond(call)) call.respondText("ok") }
                get("/mcp") { if (acceptOriginOrRespond(call)) call.respondText("", status = HttpStatusCode.MethodNotAllowed) }
                post("/mcp") { handle(call, guard) }
            }
        }.start(wait = false)
    }

    fun stop() {
        engine?.stop(500, 1500)
        engine = null
    }

    private suspend fun handle(call: ApplicationCall, guard: BearerAuthGuard) {
        if (!acceptOriginOrRespond(call)) return
        val verdict = guard.check(call.request.header("Authorization"))
        if (!verdict.allowed) {
            if (verdict.delayMs > 0) delay(verdict.delayMs)
            call.respondText("""{"error":"unauthorized"}""", status = HttpStatusCode.Unauthorized)
            return
        }
        val req = try { JSONObject(call.receiveText()) } catch (_: Exception) {
            call.respondText(rpcError(JSONObject.NULL, -32700, "parse error").toString()); return
        }
        val method = req.optString("method")
        val id = req.opt("id")
        val params = req.optJSONObject("params") ?: JSONObject()

        if (!McpTransportPolicy.acceptsProtocolVersion(method, call.request.header("MCP-Protocol-Version"))) {
            call.respondText(
                rpcError(id ?: JSONObject.NULL, -32600, "unsupported MCP-Protocol-Version; supported=${McpTransportPolicy.SUPPORTED_PROTOCOL_VERSION}").toString(),
                ContentType.Application.Json, HttpStatusCode.BadRequest,
            )
            return
        }
        if (id == null || id == JSONObject.NULL) {
            call.respondText("", status = HttpStatusCode.Accepted); return
        }

        val response = try {
            when (method) {
                "initialize" -> rpcResult(
                    id,
                    JSONObject()
                        .put("protocolVersion", McpTransportPolicy.negotiateProtocolVersion(params.opt("protocolVersion") as? String))
                        .put("capabilities", JSONObject().put("tools", JSONObject()))
                        .put("serverInfo", JSONObject().put("name", "mobile-agent-gateway").put("version", BuildConfig.VERSION_NAME)),
                )
                "ping" -> rpcResult(id, JSONObject())
                "tools/list" -> rpcResult(id, JSONObject().put("tools", ToolRegistry.listToolsJson()))
                "resources/list" -> rpcResult(id, JSONObject().put("resources", JSONArray()))
                "prompts/list" -> rpcResult(id, JSONObject().put("prompts", JSONArray()))
                "tools/call" -> {
                    val result = withContext(Dispatchers.IO) {
                        ToolRegistry.call(params.optString("name"), params.optJSONObject("arguments") ?: JSONObject())
                    }
                    val content = JSONArray().put(JSONObject().put("type", "text").put("text", result.envelope.toString()))
                    result.imageBase64?.let { content.put(JSONObject().put("type", "image").put("data", it).put("mimeType", result.imageMime)) }
                    rpcResult(id, JSONObject().put("content", content).put("isError", McpTransportPolicy.toolResultIsError(result.envelope)))
                }
                else -> rpcError(id, -32601, "method not found: $method")
            }
        } catch (ce: CancellationException) {
            throw ce
        } catch (t: Throwable) {
            Log.w("McpServer", "Unhandled error for method=$method: ${t.javaClass.simpleName}")
            McpTransportPolicy.internalErrorJsonRpc(id, t)
        }
        call.respondText(response.toString(), ContentType.Application.Json)
    }

    private suspend fun acceptOriginOrRespond(call: ApplicationCall): Boolean {
        if (McpTransportPolicy.acceptsOrigin(call.request.header("Origin"))) return true
        call.respondText("""{"error":"forbidden_origin"}""", ContentType.Application.Json, HttpStatusCode.Forbidden)
        return false
    }

    private fun rpcResult(id: Any, result: JSONObject) = JSONObject().put("jsonrpc", "2.0").put("id", id).put("result", result)
    private fun rpcError(id: Any, code: Int, message: String) =
        JSONObject().put("jsonrpc", "2.0").put("id", id).put("error", JSONObject().put("code", code).put("message", message))
}
