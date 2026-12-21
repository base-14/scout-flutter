package com.base14.scout_flutter

import org.json.JSONArray
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * JVM tests for [ThreadDumpCollector.captureMainThread], with a parked
 * thread standing in for the wedged main thread.
 */
class ThreadDumpCollectorTest {
    private val release = CountDownLatch(1)
    private val parked = CountDownLatch(1)
    private var thread: Thread? = null

    @After
    fun tearDown() {
        release.countDown()
        thread?.join(2_000)
    }

    private fun startStuckThread(depth: Int = 0): Thread {
        val t = Thread({ recurse(depth) }, "fake-main")
        t.start()
        assertTrue(parked.await(2, TimeUnit.SECONDS))
        // Let it reach the wait inside await(), but don't hang the build if it never does.
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (t.state != Thread.State.WAITING) {
            assertTrue("fake-main never parked: ${t.state}", System.nanoTime() < deadline)
            Thread.sleep(5)
        }
        thread = t
        return t
    }

    private fun recurse(depth: Int) {
        if (depth > 0) return recurse(depth - 1)
        stuckOnMainThread()
    }

    private fun stuckOnMainThread() {
        parked.countDown()
        release.await()
    }

    @Test
    fun capturesOnlyTheGivenThread() {
        val t = startStuckThread()

        val dump = ThreadDumpCollector.captureMainThread(t)

        val stack = dump["main_thread_stack"] as String
        assertTrue(stack, stack.contains("stuckOnMainThread"))
        assertFalse(dump.containsKey("thread_count"))

        val threads = JSONArray(dump["threads_json"] as String)
        assertEquals(1, threads.length())
        val entry = threads.getJSONObject(0)
        assertEquals("fake-main", entry.getString("name"))
        assertEquals("WAITING", entry.getString("state"))
        assertEquals(t.priority, entry.getInt("priority"))
        assertEquals(false, entry.getBoolean("daemon"))
        val frames = entry.getJSONArray("frames")
        assertTrue(frames.length() > 0)
        assertTrue(frames.getString(0).isNotEmpty())
        assertTrue((0 until frames.length()).any { frames.getString(it).contains("stuckOnMainThread") })
        assertTrue("untruncated: no \"...\"", frames.length() < 64 && frames.getString(frames.length() - 1) != "...")
    }

    @Test
    fun capsFramesAt64AndMarksTheCut() {
        val t = startStuckThread(depth = 200)

        val dump = ThreadDumpCollector.captureMainThread(t)

        val stack = dump["main_thread_stack"] as String
        assertTrue(stack.endsWith("..."))
        assertEquals(64, stack.lines().count { it.isNotEmpty() && it != "..." })
        // Like scout-android: 64 frames, then a "..." entry.
        val frames = JSONArray(dump["threads_json"] as String).getJSONObject(0).getJSONArray("frames")
        assertEquals(65, frames.length())
        assertEquals("...", frames.getString(64))
    }

    @Test
    fun terminatedThreadStillGivesTheSameShape() {
        val t = Thread {}
        t.start()
        t.join()

        val dump = ThreadDumpCollector.captureMainThread(t)

        assertEquals("", dump["main_thread_stack"])
        assertFalse(dump.containsKey("thread_count"))
        assertEquals(1, JSONArray(dump["threads_json"] as String).length())
    }
}
