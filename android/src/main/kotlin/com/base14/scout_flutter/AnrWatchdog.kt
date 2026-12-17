package com.base14.scout_flutter

import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Detects main-thread hangs by posting a ping to the main looper and
 * measuring how long it stays unanswered.
 *
 * The watchdog thread polls every [tickMs] while a ping is pending, so a
 * hang is detected as soon as the pending time reaches [thresholdMs] —
 * regardless of where in the ping cycle the hang started. (A previous
 * implementation slept for the full threshold between ping and check,
 * which made detection phase-dependent: a hang of threshold+X ms was only
 * caught if the ping happened to land inside the hang — ~X/threshold odds.)
 *
 * Fires [onAnrDetected] once per hang, from the watchdog thread while the
 * main thread is still wedged (so callers can capture a live thread dump),
 * and re-arms only after the main thread answers the ping (recovery).
 *
 * A pause of the whole process is not judged as a hang: when one of the
 * watchdog's sleeps overshoots by more than [overshootToleranceMs], the
 * process was paused (a debugger, the cached-apps freezer, an overloaded
 * host) and the main thread had no chance to answer either. The main thread
 * then gets [recoveryWindowMs] to answer before the raw pending time is
 * judged again, without the pause, once per ping (under steady starvation
 * every sleep oversleeps, and a window each time would never judge the hang); judging at once made a healthy app report an ANR right after
 * it resumed. A main thread still stuck after the window is reported, as
 * scout-android does, with the first pause taken out of its length.
 *
 * [poster], [nanoClock] and [sleeper] are injectable for JVM tests; production uses the
 * main looper and System.nanoTime.
 */
class AnrWatchdog(
    private val thresholdMs: Long,
    private val onAnrDetected: (Long) -> Unit,
    poster: ((Runnable) -> Unit)? = null,
    private val tickMs: Long = 100L,
    private val idleGapMs: Long = 500L,
    private val overshootToleranceMs: Long = 1_000L,
    private val recoveryWindowMs: Long = 1_000L,
    private val nanoClock: () -> Long = System::nanoTime,
    private val sleeper: (Long) -> Unit = Thread::sleep,
) {
    private var watchdogThread: Thread? = null
    @Volatile private var running = false

    private val poster: (Runnable) -> Unit =
        poster ?: { r -> Handler(Looper.getMainLooper()).post(r) }

    fun start() {
        if (running) return
        running = true
        watchdogThread = Thread({
            while (running) {
                val responded = AtomicBoolean(false)
                val postedAtNs = nanoClock()
                var judgeFromNs = Long.MIN_VALUE
                // Once per ping: under steady starvation every poll oversleeps,
                // and re-granting the window each time would never judge it.
                var graceGiven = false
                // That oversleep: the pause, taken out of the pending time.
                var pausedNs = 0L
                poster { responded.set(true) }

                var fired = false
                // Poll while the ping is unanswered; fire once when the
                // pending time crosses the threshold. The cycle (and thus
                // the hang scope) ends only when the ping is answered.
                while (running && !responded.get()) {
                    val sleptFromNs = nanoClock()
                    if (!sleepQuietly(tickMs)) return@Thread
                    val nowNs = nanoClock()
                    val overshootMs = (nowNs - sleptFromNs) / 1_000_000 - tickMs
                    // The process was paused: the main thread gets a window
                    // to answer the ping before it is judged.
                    if (overshootMs > overshootToleranceMs && !graceGiven) {
                        graceGiven = true
                        pausedNs = overshootMs * 1_000_000
                        judgeFromNs = nowNs + recoveryWindowMs * 1_000_000
                    }
                    if (fired || responded.get() || nowNs < judgeFromNs) continue
                    val pendingMs = (nowNs - postedAtNs - pausedNs) / 1_000_000
                    if (pendingMs >= thresholdMs) {
                        fired = true
                        onAnrDetected(pendingMs)
                    }
                }

                // Ping answered → main thread recovered → re-armed by the
                // next cycle. The idle gap bounds the blind window between
                // pings (worst-case undetected prefix of a hang).
                if (!sleepQuietly(idleGapMs)) return@Thread
            }
        }, "scout-anr-watchdog")
        watchdogThread?.start()
    }

    fun stop() {
        running = false
        watchdogThread?.interrupt()
        watchdogThread = null
    }

    private fun sleepQuietly(ms: Long): Boolean =
        try {
            sleeper(ms)
            true
        } catch (e: InterruptedException) {
            false
        }
}
