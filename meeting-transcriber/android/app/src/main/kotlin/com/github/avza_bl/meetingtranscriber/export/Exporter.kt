package com.github.avza_bl.meetingtranscriber.export

import com.github.avza_bl.meetingtranscriber.core.Json
import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.MeetingFolder
import com.github.avza_bl.meetingtranscriber.core.MeetingStore
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptDocument
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** One translation of a transcript: the same lines, the target's text in place of each speech line's own. */
data class Translation(
    /** The target's English name (languages.json), which names the file. */
    val language: String,
    /** One text per line of the transcript; null keeps the line as it is (a note, or speech that was not translated). */
    val texts: List<String?>,
    /** Speech lines whose language this phone cannot translate, by that language's English name. */
    val untranslated: Map<String, Int> = emptyMap(),
) {
    /** The file's text: as render() writes a translation (mt.py:5663-5665), with a note first when lines were left in
     *  their own language (the iPhone writes the same note, ending "on this iPhone"). */
    fun text(lines: List<TranscriptLine>): String {
        if (untranslated.isEmpty()) return Transcript.render(lines, texts.ifEmpty { lines.map { null } })
        val count = untranslated.values.sum()
        val names = untranslated.keys.sorted().joinToString(", ")
        val note = TranscriptLine.note(
            "$count line${if (count == 1) "" else "s"} in $names ${if (count == 1) "was" else "were"} not translated: " +
                "not available on this phone", null,
        )
        return Transcript.render(listOf(note) + lines, listOf<String?>(null) + texts)
    }
}

/**
 * The export folder: `<exports>/<yy-mm-dd hh>/<stem>.transcript.txt`, `<stem>.<Language>.txt` and `<stem>.wav`, the
 * Mac app's output folder layout (FORMAT.md section 3), with the hour the meeting began and a stem no other meeting of
 * that hour uses (claim_stem). The stem each meeting was given is kept in [stemsFile], so writing again replaces its
 * files. The audio is a hard link to the meeting's audio.wav where the file system allows it (no second copy).
 */
class Exporter(val exports: File, private val stemsFile: File) {
    fun hourFolder(meetingFolder: File): File = File(exports, hour(meetingFolder.name))

    private fun hour(folderName: String): String = MeetingFolder.hourStamp(folderName) ?: MeetingFolder.hourStamp(Instant.now())

    @Synchronized
    private fun readStems(): MutableMap<String, String> {
        if (!stemsFile.isFile) return LinkedHashMap()
        return try {
            LinkedHashMap(Json.parse(stemsFile.readText()).obj.mapValues { it.value.string ?: "" }.filterValues { it.isNotEmpty() })
        } catch (_: IllegalArgumentException) {
            LinkedHashMap()
        }
    }

    @Synchronized
    private fun writeStems(stems: Map<String, String>) {
        stemsFile.parentFile?.mkdirs()
        MeetingStore.writeAtomically(stemsFile, Json.Obj(stems.toSortedMap().mapValues { Json.Str(it.value) }).write())
    }

    /** The stem the meeting was given, or null (nothing was exported yet). */
    fun knownStem(meetingFolder: File): String? = readStems()[meetingFolder.name]

    /** The meeting's stem: the one it was given before, else claim_stem among the files of the hour and the stems other
     *  meetings of that hour were given. */
    @Synchronized
    fun stem(meetingFolder: File): String {
        val name = meetingFolder.name
        val stems = readStems()
        stems[name]?.let { return it }
        val existing = (hourFolder(meetingFolder).list()?.toList() ?: emptyList()) +
            stems.filter { it.key != name && hour(it.key) == hour(name) }.map { "${it.value}.given" }
        val stem = MeetingFolder.claimStem(MeetingFolder.exportStem(name), existing)
        stems[name] = stem
        writeStems(stems)
        return stem
    }

    /** Writes the transcript, its translations and the audio; returns the files written. */
    fun export(meetingFolder: File, document: TranscriptDocument, translations: List<Translation> = emptyList(),
               audio: Boolean = true): List<File> {
        val hour = hourFolder(meetingFolder)
        hour.mkdirs()
        val stem = stem(meetingFolder)
        val written = ArrayList<File>()
        val transcript = File(hour, Transcript.transcriptFileName(stem))
        MeetingStore.writeAtomically(transcript, Transcript.render(document.lines))
        written.add(transcript)
        for (t in translations) written.add(writeTranslation(meetingFolder, document, t))
        if (audio) audioFile(meetingFolder)?.let(written::add)
        return written
    }

    fun writeTranslation(meetingFolder: File, document: TranscriptDocument, translation: Translation): File {
        val hour = hourFolder(meetingFolder)
        hour.mkdirs()
        val file = File(hour, Transcript.translationFileName(stem(meetingFolder), translation.language))
        MeetingStore.writeAtomically(file, translation.text(document.lines))
        return file
    }

    /** `<stem>.wav` beside the text files: a hard link to audio.wav, or a copy. */
    fun audioFile(meetingFolder: File): File? {
        val source = File(meetingFolder, MeetingFiles.AUDIO)
        if (!source.isFile) return null
        val hour = hourFolder(meetingFolder)
        hour.mkdirs()
        val target = File(hour, "${stem(meetingFolder)}.wav")
        if (target.isFile && target.length() == source.length()) return target
        target.delete()
        try {
            Files.createLink(target.toPath(), source.toPath())
        } catch (_: Exception) {
            Files.copy(source.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
        return target
    }

    /** The files of a meeting's export, as far as they exist: the transcript first, then the translations; and the
     *  audio. */
    fun exported(meetingFolder: File): Pair<List<File>, File?> {
        val stem = knownStem(meetingFolder) ?: return Pair(emptyList(), null)
        val hour = hourFolder(meetingFolder)
        val names = hour.list()?.toList() ?: emptyList()
        val transcript = Transcript.transcriptFileName(stem)
        val text = names.filter { it.startsWith("$stem.") && it.endsWith(".txt") && isOwn(stem, it) }
            .sortedWith(compareBy<String> { it != transcript }.thenBy { it }).map { File(hour, it) }
        val wav = File(hour, "$stem.wav")
        return Pair(text, wav.takeIf { it.isFile })
    }

    /** The translations written for a meeting, by language name (from the file names). */
    fun translations(meetingFolder: File): Map<String, File> {
        val stem = knownStem(meetingFolder) ?: return emptyMap()
        return exported(meetingFolder).first.filter { it.name != Transcript.transcriptFileName(stem) }
            .associateBy { it.name.removePrefix("$stem.").removeSuffix(".txt") }
    }

    /** `<stem>.<x>.txt` with no further dot in x: a file of this stem, not of `<stem>.<more>` (another stem). */
    private fun isOwn(stem: String, name: String) = !name.removePrefix("$stem.").removeSuffix(".txt").contains('.')

    /** Deletes the meeting's exported files and forgets its stem. */
    @Synchronized
    fun delete(meetingFolder: File) {
        val (text, audio) = exported(meetingFolder)
        for (f in text) f.delete()
        audio?.delete()
        val stems = readStems()
        if (stems.remove(meetingFolder.name) != null) writeStems(stems)
        hourFolder(meetingFolder).takeIf { it.list()?.isEmpty() == true }?.delete()
    }

    /** A meeting was renamed (its folder is now [newFolder]): its files get the new name's stem. */
    @Synchronized
    fun rename(oldFolder: File, newFolder: File) {
        val (text, audio) = exported(oldFolder)
        val oldStem = knownStem(oldFolder)
        val stems = readStems()
        stems.remove(oldFolder.name)
        writeStems(stems)
        if (oldStem == null) return
        val newStem = stem(newFolder)
        val hour = hourFolder(newFolder)
        for (f in text + listOfNotNull(audio)) {
            val target = File(hour, newStem + f.name.removePrefix(oldStem))
            if (!f.renameTo(target)) throw IOException("cannot rename ${f.name}")
        }
    }

    companion object {
        /**
         * The zip for the Mac app (FORMAT.md section 3): `<folder>.zip` holding `<folder>/audio.wav` and nothing else, so
         * the Mac lists the meeting as an unfinished recording and transcribes it with its own model.
         */
        fun macZip(meetingFolder: File, out: File): File {
            val audio = File(meetingFolder, MeetingFiles.AUDIO)
            if (!audio.isFile) throw IOException("the meeting has no audio")
            out.parentFile?.mkdirs()
            ZipOutputStream(out.outputStream().buffered(1 shl 16)).use { zip ->
                zip.setLevel(Deflater.BEST_SPEED)
                zip.putNextEntry(ZipEntry("${meetingFolder.name}/"))
                zip.closeEntry()
                zip.putNextEntry(ZipEntry("${meetingFolder.name}/${MeetingFiles.AUDIO}").apply { time = audio.lastModified() })
                audio.inputStream().use { it.copyTo(zip, 1 shl 16) }
                zip.closeEntry()
            }
            return out
        }
    }
}
