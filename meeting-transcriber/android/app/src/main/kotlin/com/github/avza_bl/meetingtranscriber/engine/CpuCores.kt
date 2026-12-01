package com.github.avza_bl.meetingtranscriber.engine

import java.io.File

/**
 * The number of threads whisper.cpp gets: the phone's big cores, as whisper.cpp's Android example finds them
 * (examples/whisper.android, WhisperCpuConfig.kt at v1.9.6): the cores whose highest clock is above the lowest one;
 * without clock files, the cores of the lowest "CPU variant" in /proc/cpuinfo; at least 2.
 */
object CpuCores {
    fun threads(sys: File = File("/sys/devices/system/cpu"), cpuinfo: File = File("/proc/cpuinfo"),
                processors: Int = Runtime.getRuntime().availableProcessors()): Int {
        val lines = runCatching { cpuinfo.readLines() }.getOrNull()
        val big = if (lines == null) {
            (processors - 4).coerceAtLeast(0)
        } else {
            runCatching { byFrequencies(lines, sys) }.getOrNull()
                ?: runCatching { byVariant(lines) }.getOrNull()
                ?: (processors - 4).coerceAtLeast(0)
        }
        return big.coerceAtLeast(2)
    }

    /** The cores whose cpuinfo_max_freq is above the lowest. */
    fun byFrequencies(cpuinfo: List<String>, sys: File): Int {
        val freqs = values(cpuinfo, "processor") { n -> File(sys, "cpu$n/cpufreq/cpuinfo_max_freq").readText().trim().toInt() }
        val min = freqs.min()
        return freqs.count { it > min }
    }

    /** The cores of the lowest "CPU variant" value. */
    fun byVariant(cpuinfo: List<String>): Int {
        val variants = values(cpuinfo, "CPU variant") { it.substringAfter("0x").toInt(16) }
        val min = variants.min()
        return variants.count { it == min }
    }

    private fun values(lines: List<String>, property: String, mapper: (String) -> Int): List<Int> =
        lines.filter { it.startsWith(property) }.map { mapper(it.substringAfter(':').trim()) }.sorted()
            .also { if (it.isEmpty()) throw NoSuchElementException(property) }
}
