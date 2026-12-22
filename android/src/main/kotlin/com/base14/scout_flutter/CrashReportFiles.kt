package com.base14.scout_flutter

import java.io.File

/**
 * The saved crash report files (`crash_*.json`) the JVM handler and the
 * native signal handler write, read on the next launch. Android-free, so
 * the JVM unit tests cover it.
 */
internal object CrashReportFiles {
    const val PREFIX = "crash_"

    /// Key on a report read with keep = true: its file name, for [delete].
    /// Not a crash_ key, so it is never sent.
    const val FILE_KEY = "scout_file"

    /**
     * The reports in [dir], oldest first, each parsed by [parse]. With
     * [keep], each file stays on disk and its report carries its name under
     * [FILE_KEY], until [delete] removes it once the report is safely stored
     * for sending; otherwise each file is deleted as it is read. Files
     * [discard] picks (a disabled period's) and unreadable ones are deleted
     * either way.
     */
    fun read(
        dir: File,
        keep: Boolean,
        discard: (File) -> Boolean,
        parse: (String) -> MutableMap<String, Any>,
    ): List<Map<String, Any>> {
        val files = dir.listFiles { f -> f.name.startsWith(PREFIX) } ?: return emptyList()
        val reports = mutableListOf<Map<String, Any>>()
        for (file in files.sortedBy { it.lastModified() }) {
            if (discard(file)) {
                file.delete()
                continue
            }
            try {
                val report = parse(file.readText())
                if (keep) report[FILE_KEY] = file.name
                reports.add(report)
                if (keep) continue
            } catch (_: Exception) {}
            file.delete()
        }
        return reports
    }

    /// Deletes the reports [names] in [dir] (file names, as [read] handed
    /// them out). Anything that isn't a report's file name is ignored.
    fun delete(dir: File, names: List<String>) {
        for (name in names) {
            if (!name.startsWith(PREFIX) || name.contains('/') || name.contains('\\')) continue
            try { File(dir, name).delete() } catch (_: Exception) {}
        }
    }

    /// When the newest report in [dir] was written (epoch ms), or null when
    /// there is none.
    fun newestMillis(dir: File): Long? = try {
        dir.listFiles { f -> f.name.startsWith(PREFIX) }?.maxOfOrNull { it.lastModified() }
    } catch (_: Exception) {
        null
    }
}
