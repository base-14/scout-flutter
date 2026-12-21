package com.base14.scout_flutter

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Thread.getAllStackTraces() makes ART suspend every thread and aborts the
 * process when one doesn't suspend in time ("Thread suspension timed out").
 * The plugin must never call it; see [ThreadDumpCollector.captureMainThread].
 */
class NoGetAllStackTracesTest {

    @Test
    fun pluginSourcesNeverCallGetAllStackTraces() {
        val mainDir = File(System.getProperty("scout.pluginMainDir") ?: "../src/main")
        val sources = mainDir.walkTopDown()
            .filter { it.isFile && (it.extension == "kt" || it.extension == "java") }
            .toList()
        assertTrue("no sources under $mainDir", sources.isNotEmpty())

        val offenders = sources.filter { "getAllStackTraces" in withoutComments(it.readText()) }

        assertTrue("getAllStackTraces in: ${offenders.joinToString()}", offenders.isEmpty())
    }

    @Test
    fun commentsAreIgnoredButCodeIsNot() {
        assertTrue("x" !in withoutComments("/* x */ // x\n/** \n * x\n */"))
        assertTrue("getAllStackTraces" in withoutComments("val m = Thread.getAllStackTraces() // ok"))
        assertTrue(
            "getAllStackTraces" in withoutComments("val u = \"https://x\"; val m = Thread.getAllStackTraces()"),
        )
    }

    /** Drops block and line comments; a `//` inside a word, as in a URL, is not a comment. */
    private fun withoutComments(source: String): String =
        source
            .replace(Regex("""/\*.*?\*/""", RegexOption.DOT_MATCHES_ALL), "")
            .replace(Regex("""(^|\s)//[^\n]*""", RegexOption.MULTILINE), "$1")
}
