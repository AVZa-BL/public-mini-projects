package com.github.avza_bl.meetingtranscriber.translate

import com.github.avza_bl.meetingtranscriber.core.Language
import com.github.avza_bl.meetingtranscriber.core.LanguageTable
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import com.github.avza_bl.meetingtranscriber.engine.Cancel
import com.github.avza_bl.meetingtranscriber.export.Translation
import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.common.model.DownloadConditions
import com.google.mlkit.common.model.RemoteModelManager
import com.google.mlkit.nl.translate.TranslateLanguage
import com.google.mlkit.nl.translate.TranslateRemoteModel
import com.google.mlkit.nl.translate.Translation as MlKitTranslation
import com.google.mlkit.nl.translate.TranslatorOptions
import java.util.concurrent.TimeUnit

/**
 * Offline translation with ML Kit (com.google.mlkit:translate 17.0.3, spec 0.3 and 3.1): on-device models of about
 * 30 MB per language, downloaded on Wi-Fi unless the user allows mobile data; ML Kit translates through English. Each
 * speech line is translated from its own language (its tag) into the target; a line in a language ML Kit does not
 * have keeps its text, and the file says how many (Translation.text). Notes are never translated. ML Kit's codes are
 * Whisper's for the languages both have (en, de, ru, zh, he ...), so the two lists meet by code. Every call blocks:
 * run it on a worker thread.
 */
class Translator(private val wifiOnly: () -> Boolean) {
    private val manager: RemoteModelManager = RemoteModelManager.getInstance()

    /** The targets this phone can offer: ML Kit's languages that languages.json has, in its order. */
    fun available(table: LanguageTable): List<Language> {
        val codes = TranslateLanguage.getAllLanguages().toSet()
        return table.languages.filter { it.code in codes }
    }

    /** The languages whose model is on the phone, by code. */
    fun downloaded(): Set<String> =
        await(manager.getDownloadedModels(TranslateRemoteModel::class.java), 60).map { it.language }.toSet()

    private fun conditions(): DownloadConditions =
        DownloadConditions.Builder().apply { if (wifiOnly()) requireWifi() }.build()

    fun download(code: String) {
        await(manager.download(TranslateRemoteModel.Builder(code).build(), conditions()), 30 * 60)
    }

    fun delete(code: String) {
        await(manager.deleteDownloadedModel(TranslateRemoteModel.Builder(code).build()), 60)
    }

    /**
     * The translation of a transcript's lines into [target]; [progress] gets (lines done, lines to translate).
     * [canDownload]: the network allows downloads now. When a language model is missing and it does not, this throws
     * at once (ML Kit would wait for Wi-Fi).
     */
    fun translate(lines: List<TranscriptLine>, target: Language, table: LanguageTable, cancel: Cancel, canDownload: Boolean,
                  progress: (Int, Int) -> Unit = { _, _ -> }): Translation {
        val supported = TranslateLanguage.getAllLanguages().toSet()
        val texts = arrayOfNulls<String>(lines.size)
        val untranslated = LinkedHashMap<String, Int>()
        val bySource = LinkedHashMap<String, MutableList<Int>>()
        for ((i, line) in lines.withIndex()) {
            val lang = line.lang
            if (!line.isSpeech || line.text.isNullOrBlank() || lang == null || lang == target.code) continue
            if (lang !in supported || target.code !in supported) {
                val name = table.nameOf(lang) ?: lang
                untranslated[name] = (untranslated[name] ?: 0) + 1
            } else {
                bySource.getOrPut(lang) { ArrayList() }.add(i)
            }
        }
        if (!canDownload && bySource.isNotEmpty()) {
            // English is ML Kit's pivot and comes with it; the other models must be on the phone.
            val missing = (bySource.keys + target.code - "en") - downloaded()
            if (missing.isNotEmpty()) {
                throw java.io.IOException(
                    "needs ${missing.joinToString(", ") { table.nameOf(it) ?: it }} downloaded: connect to Wi-Fi, or " +
                        "allow mobile data in Settings",
                )
            }
        }
        val total = bySource.values.sumOf { it.size }
        var done = 0
        progress(0, total)
        for ((source, indices) in bySource) {
            cancel.check()
            val client = MlKitTranslation.getClient(
                TranslatorOptions.Builder().setSourceLanguage(source).setTargetLanguage(target.code).build(),
            )
            try {
                await(client.downloadModelIfNeeded(conditions()), 10 * 60)
                for (i in indices) {
                    cancel.check()
                    texts[i] = await(client.translate(lines[i].text!!), 120)
                    progress(++done, total)
                }
            } finally {
                client.close()
            }
        }
        return Translation(target.name, texts.toList(), untranslated)
    }

    private fun <T> await(task: Task<T>, seconds: Long): T = Tasks.await(task, seconds, TimeUnit.SECONDS)
}
