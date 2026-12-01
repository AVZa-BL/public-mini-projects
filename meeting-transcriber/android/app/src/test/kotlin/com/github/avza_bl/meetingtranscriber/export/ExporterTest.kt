package com.github.avza_bl.meetingtranscriber.export

import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptDocument
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import com.github.avza_bl.meetingtranscriber.core.WavHeader
import com.github.avza_bl.meetingtranscriber.engine.Shared
import java.io.File
import java.util.zip.ZipFile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The export folder (FORMAT.md section 3) and the zip for the Mac app. */
class ExporterTest {
    private val lines = listOf(
        TranscriptLine.note("Transcribed on the phone (Pixel) with ggml-tiny-q5_1.bin, whisper.cpp 1.9.6, Silero VAD 6.2.0", null),
        TranscriptLine.speech(4.1, "en", 0.98, "Let's start with the budget.", end = 8.9),
        TranscriptLine.speech(9.4, "de", 0.41, "Danke, das passt.", end = 14.0, guess = true),
        TranscriptLine.speech(15.0, "yo", 0.9, "Ẹ ku aaro.", end = 16.0),
    )
    private val doc = TranscriptDocument("phone:Pixel:audio.wav", "ggml-tiny-q5_1.bin", lines)

    private fun meeting(root: File, name: String): File = File(root, "data/$name").apply {
        mkdirs()
        File(this, MeetingFiles.AUDIO).writeBytes(WavHeader.make(32000) + ByteArray(32000))
    }

    @Test
    fun aMeetingIsExportedIntoItsHourWithItsName() {
        val root = Shared.temp()
        val exporter = Exporter(File(root, "export/Meeting Transcriber"), File(root, "stems.json"))
        val folder = meeting(root, "20261129-140500-weekly")
        val files = exporter.export(folder, doc)
        val hour = File(root, "export/Meeting Transcriber/26-11-29 14")
        assertEquals(listOf(File(hour, "weekly.transcript.txt"), File(hour, "weekly.wav")), files)
        assertEquals(Transcript.render(lines), File(hour, "weekly.transcript.txt").readText())
        assertTrue(File(hour, "weekly.wav").readBytes().contentEquals(File(folder, MeetingFiles.AUDIO).readBytes()))
        assertEquals("weekly", exporter.knownStem(folder))
    }

    @Test
    fun aSecondMeetingOfTheHourGetsTheNextNumber() {
        val root = Shared.temp()
        val exporter = Exporter(File(root, "export/Meeting Transcriber"), File(root, "stems.json"))
        val a = meeting(root, "20261129-140500")
        val b = meeting(root, "20261129-142000")
        val c = meeting(root, "20261129-143000-weekly")
        assertEquals("recording", exporter.stem(a))
        assertEquals("recording-2", exporter.stem(b))         // a's files are not written yet: its given stem counts
        assertEquals("weekly", exporter.stem(c))
        assertEquals("recording", exporter.stem(a))             // the stem stays the meeting's
        exporter.export(b, doc)
        assertEquals(File(root, "export/Meeting Transcriber/26-11-29 14/recording-2.transcript.txt"), exporter.exported(b).first.single())
    }

    @Test
    fun aTranslationHasTheSameLinesAndANoteForWhatWasNotTranslated() {
        val root = Shared.temp()
        val exporter = Exporter(File(root, "export/Meeting Transcriber"), File(root, "stems.json"))
        val folder = meeting(root, "20261129-140500-weekly")
        val t = Translation("German", listOf(null, "Fangen wir mit dem Budget an.", null, null), mapOf("Yoruba" to 1))
        val file = exporter.writeTranslation(folder, doc, t)
        assertEquals("weekly.German.txt", file.name)
        assertEquals(
            "# 1 line in Yoruba was not translated: not available on this phone\n" +
                "# Transcribed on the phone (Pixel) with ggml-tiny-q5_1.bin, whisper.cpp 1.9.6, Silero VAD 6.2.0\n" +
                "[00:00:04] [en] Fangen wir mit dem Budget an.\n" +
                "[00:00:09] [de?] Danke, das passt.\n" +
                "[00:00:15] [yo] Ẹ ku aaro.\n",
            file.readText(),
        )
        assertEquals(mapOf("German" to file), exporter.translations(folder))
        // Without lines left out the file is render() with the translated texts.
        val plain = Translation("English_US", listOf(null, null, "Thanks, that works.", null))
        assertEquals(Transcript.render(lines, plain.texts), plain.text(lines))
    }

    @Test
    fun renameMovesTheFilesAndDeleteRemovesThem() {
        val root = Shared.temp()
        val exporter = Exporter(File(root, "export/Meeting Transcriber"), File(root, "stems.json"))
        val folder = meeting(root, "20261129-140500-weekly")
        exporter.export(folder, doc, listOf(Translation("German", lines.map { null })))
        val renamed = File(folder.parentFile, "20261129-140500-budget")
        assertTrue(folder.renameTo(renamed))
        exporter.rename(folder, renamed)
        val hour = File(root, "export/Meeting Transcriber/26-11-29 14")
        assertEquals(listOf("budget.German.txt", "budget.transcript.txt", "budget.wav"), hour.list()!!.sorted())
        assertNull(exporter.knownStem(folder))
        exporter.delete(renamed)
        assertFalse(hour.exists())
        assertNull(exporter.knownStem(renamed))
    }

    @Test
    fun theZipForTheMacHoldsTheFolderWithItsAudioOnly() {
        val root = Shared.temp()
        val folder = meeting(root, "20261129-140500-weekly")
        File(folder, MeetingFiles.TRANSCRIPT).writeText("{}")
        File(folder, MeetingFiles.PHONE).writeText("{}")
        val zip = Exporter.macZip(folder, File(root, "share/20261129-140500-weekly.zip"))
        ZipFile(zip).use { z ->
            assertEquals(listOf("20261129-140500-weekly/", "20261129-140500-weekly/audio.wav"), z.entries().toList().map { it.name })
            val bytes = z.getInputStream(z.getEntry("20261129-140500-weekly/audio.wav")).readBytes()
            assertTrue(bytes.contentEquals(File(folder, MeetingFiles.AUDIO).readBytes()))
        }
    }
}
