package dev.magina.gateway.core

import dev.magina.gateway.testing.ConfirmationIdGenerator
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GatewayCoreTest {
    private val token = "fixture-token-NOT-A-REAL-SECRET"

    @Test
    fun `bearer auth guard allows exact bearer, rejects malformed, backs off with cap, resets on success, and compares in constant time`() {
        val guard = BearerAuthGuard(token, freeAttempts = 3, stepDelayMs = 100, maxDelayMs = 500)
        assertEquals(BearerAuthGuard.Verdict(true, 0L), guard.check("Bearer $token"))
        for (bad in listOf(null, "", token, "Basic $token", "Bearer ${token.dropLast(1)}x")) {
            assertFalse(guard.check(bad).allowed)
        }
        val g2 = BearerAuthGuard(token, freeAttempts = 3, stepDelayMs = 100, maxDelayMs = 500)
        repeat(3) { assertEquals(0L, g2.check("Bearer wrong").delayMs) }
        assertEquals(100L, g2.check("Bearer wrong").delayMs)
        assertEquals(200L, g2.check("Bearer wrong").delayMs)
        repeat(10) { g2.check("Bearer wrong") }
        assertEquals(500L, g2.check("Bearer wrong").delayMs)
        assertEquals(BearerAuthGuard.Verdict(true, 0L), g2.check("Bearer $token"))
        assertEquals(0L, g2.check("Bearer wrong").delayMs)

        assertTrue(BearerAuthGuard.constantTimeEquals("abc", "abc") && BearerAuthGuard.constantTimeEquals("", ""))
        for ((a, b) in listOf("abc" to "abd", "abc" to "ab", "ab" to "abc", "x0123456789" to "y0123456789", "0123456789x" to "0123456789y")) {
            assertFalse(BearerAuthGuard.constantTimeEquals(a, b))
        }
    }

    @Test
    fun `token store reuses existing, persists before returning, refuses unpersisted cache, and deduplicates concurrent first reads`() {
        val writes = AtomicInteger()
        val existing = TokenStore({ "existing-token" }, { writes.incrementAndGet(); true }, { "unused" })
        assertEquals("existing-token", existing.current())
        assertEquals(0, writes.get())

        var persisted: String? = null
        val fresh = TokenStore({ persisted }, { persisted = it; true }, { "fresh-token" })
        assertEquals("fresh-token", fresh.current())
        assertEquals("fresh-token", persisted)

        var failAttempts = 0
        val failing = TokenStore({ null }, { failAttempts++; false }, { "fresh-token" })
        repeat(2) { assertTrue(runCatching { failing.current() }.exceptionOrNull() is IllegalStateException) }
        assertEquals(2, failAttempts)

        val generated = AtomicInteger()
        val concWrites = AtomicInteger()
        var concPersisted: String? = null
        val concurrent = TokenStore({ concPersisted }, { concPersisted = it; concWrites.incrementAndGet(); true }, { "token-${generated.incrementAndGet()}" })
        val threads = 16
        val start = CountDownLatch(1)
        val done = CountDownLatch(threads)
        val results = Collections.synchronizedList(mutableListOf<String>())
        repeat(threads) {
            Thread { start.await(); results.add(concurrent.current()); done.countDown() }.start()
        }
        start.countDown()
        done.await()
        assertEquals(threads, results.size)
        assertEquals(1, results.toSet().size)
        assertEquals(1, generated.get())
        assertEquals(1, concWrites.get())

        val a = TokenStore.newToken()
        val b = TokenStore.newToken()
        assertTrue(a.matches(Regex("^[0-9a-f]{32}$")) && a != b)
    }

    @Test
    fun `confirmation ids are 12-char hex and unique`() {
        val ids = List(128) { ConfirmationIdGenerator.next() }
        assertEquals(ids.size, ids.toSet().size)
        assertTrue(ids.all { it.matches(Regex("^[a-f0-9]{12}$")) })
    }
}
