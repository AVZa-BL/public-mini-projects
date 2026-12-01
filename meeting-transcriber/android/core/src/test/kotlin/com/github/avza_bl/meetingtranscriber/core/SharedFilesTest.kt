package com.github.avza_bl.meetingtranscriber.core

import java.io.File
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** The tests find meeting-transcriber/shared through the system property the build sets (core/build.gradle.kts). */
class SharedFilesTest {
    private val shared = File(System.getProperty("mt.shared") ?: error("system property mt.shared is not set"))

    @Test
    fun madeUpPatternsAreThere() {
        val file = File(shared, "made_up.json")
        assertTrue(file.isFile, "missing: $file")
        val text = file.readText(Charsets.UTF_8)
        assertTrue(Regex("\"schema\"\\s*:\\s*1\\b").containsMatchIn(text), "made_up.json is not schema 1")
        assertTrue(text.contains("\"lists\""), "made_up.json has no pattern lists")
    }
}
