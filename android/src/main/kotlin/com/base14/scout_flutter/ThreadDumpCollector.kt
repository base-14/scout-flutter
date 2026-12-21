package com.base14.scout_flutter

import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject

object ThreadDumpCollector {

    private const val MAX_FRAMES_PER_THREAD = 64

    fun capture(): Map<String, Any> =
        try {
            captureMainThread(Looper.getMainLooper().thread)
        } catch (_: Throwable) {
            HashMap()
        }

    /**
     * Captures only [mainThread]'s stack. Never use Thread.getAllStackTraces()
     * here: it makes ART suspend every thread, and if one doesn't suspend
     * within ART's timeout the runtime aborts the whole process ("Thread
     * suspension timed out"). Full all-thread dumps come from
     * ExitInfoCollector (ApplicationExitInfo, Android 11+).
     *
     * `threads_json` keeps its shape, holding just the main thread.
     * `thread_count` is not sent: the RUM UI reads it as the process's
     * thread count, which this no longer measures.
     */
    internal fun captureMainThread(mainThread: Thread): Map<String, Any> {
        val out = HashMap<String, Any>()
        val frames = try {
            mainThread.stackTrace
        } catch (_: Throwable) {
            return out
        }
        try {
            out["main_thread_stack"] = formatStack(frames)
        } catch (_: Throwable) {
        }
        try {
            out["threads_json"] = threadsJson(mainThread, frames)
        } catch (_: Throwable) {
        }
        return out
    }

    private fun formatStack(frames: Array<StackTraceElement>): String {
        val sb = StringBuilder()
        var count = 0
        for (frame in frames) {
            if (count >= MAX_FRAMES_PER_THREAD) {
                sb.append("...")
                break
            }
            sb.append(frame.toString()).append('\n')
            count++
        }
        return sb.toString()
    }

    private fun threadsJson(thread: Thread, frames: Array<StackTraceElement>): String {
        val obj = JSONObject()
        obj.put("name", thread.name)
        obj.put("state", thread.state.name)
        obj.put("priority", thread.priority)
        obj.put("daemon", thread.isDaemon)
        val frameArr = JSONArray()
        var count = 0
        for (frame in frames) {
            if (count >= MAX_FRAMES_PER_THREAD) {
                frameArr.put("...")
                break
            }
            frameArr.put(frame.toString())
            count++
        }
        obj.put("frames", frameArr)
        return JSONArray().put(obj).toString()
    }
}
