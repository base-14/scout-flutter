package com.base14.scout_flutter

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class CrashReportFilesTest {

    private fun dirWith(vararg files: Pair<String, String>): File {
        val dir = Files.createTempDirectory("scout_crash_files").toFile()
        dir.deleteOnExit()
        var mtime = 1_700_000_000_000L
        for ((name, text) in files) {
            File(dir, name).apply {
                writeText(text)
                setLastModified(mtime)
            }
            mtime += 1000
        }
        return dir
    }

    private val parse: (String) -> MutableMap<String, Any> = { text ->
        val json = JSONObject(text)
        mutableMapOf("crash_report_id" to json.getString("id"))
    }

    private fun names(dir: File) = dir.list()!!.sorted()

    @Test
    fun keptReportsStayOnDiskUntilDeletedByName() {
        val dir = dirWith(
            "crash_1.json" to """{"id":"a"}""",
            "crash_2.json" to """{"id":"b"}""",
            "disabled_since" to "0",
        )
        val reports = CrashReportFiles.read(dir, keep = true, discard = { false }, parse = parse)
        assertEquals(listOf("a", "b"), reports.map { it["crash_report_id"] })
        assertEquals(listOf("crash_1.json", "crash_2.json"), reports.map { it[CrashReportFiles.FILE_KEY] })
        assertEquals(listOf("crash_1.json", "crash_2.json", "disabled_since"), names(dir))

        // A launch that dies before deleting them reads them again.
        assertEquals(2, CrashReportFiles.read(dir, keep = true, discard = { false }, parse = parse).size)

        CrashReportFiles.delete(dir, listOf("crash_1.json"))
        assertEquals(listOf("crash_2.json", "disabled_since"), names(dir))
    }

    @Test
    fun withoutKeepEachReportIsDeletedAsItIsRead() {
        val dir = dirWith("crash_1.json" to """{"id":"a"}""")
        val reports = CrashReportFiles.read(dir, keep = false, discard = { false }, parse = parse)
        assertEquals(1, reports.size)
        assertFalse(reports.single().containsKey(CrashReportFiles.FILE_KEY))
        assertTrue(names(dir).isEmpty())
    }

    @Test
    fun unreadableAndDiscardedReportsAreDeletedEvenWhenKept() {
        val dir = dirWith(
            "crash_1.json" to "{not json",
            "crash_2.json" to """{"id":"disabled"}""",
            "crash_3.json" to """{"id":"ok"}""",
        )
        val reports = CrashReportFiles.read(dir, keep = true, discard = { it.name == "crash_2.json" }, parse = parse)
        assertEquals(listOf("ok"), reports.map { it["crash_report_id"] })
        assertEquals(listOf("crash_3.json"), names(dir))
    }

    @Test
    fun deleteOnlyTakesReportFileNames() {
        val dir = dirWith("crash_1.json" to "{}", "disabled_since" to "0")
        val outside = File(dir.parentFile, "crash_outside_${System.nanoTime()}.json").apply { writeText("{}") }
        CrashReportFiles.delete(dir, listOf("disabled_since", "../${outside.name}", "crash_missing.json"))
        assertEquals(listOf("crash_1.json", "disabled_since"), names(dir))
        assertTrue(outside.exists())
        outside.delete()
    }

    @Test
    fun newestMillisIsTheLatestReportsMtime() {
        assertNull(CrashReportFiles.newestMillis(dirWith("other.json" to "{}")))
        val dir = dirWith("crash_1.json" to "{}", "crash_2.json" to "{}")
        assertEquals(1_700_000_001_000L, CrashReportFiles.newestMillis(dir))
    }
}
