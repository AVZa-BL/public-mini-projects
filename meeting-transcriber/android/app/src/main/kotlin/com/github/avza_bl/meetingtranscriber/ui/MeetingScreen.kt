package com.github.avza_bl.meetingtranscriber.ui

import android.content.Context
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.Texts
import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.MeetingFolder
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import com.github.avza_bl.meetingtranscriber.core.PhoneState
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptDocument
import com.github.avza_bl.meetingtranscriber.export.Exporter
import com.github.avza_bl.meetingtranscriber.export.Sharing
import com.github.avza_bl.meetingtranscriber.work.Job
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private class MeetingData(
    val phone: PhoneState?,
    val document: TranscriptDocument?,
    /** Language name -> the translation file's text. */
    val translations: Map<String, String>,
)

/** Spec 4.1 screen 5: notes on top, then the lines; a tab per translation; the actions; the job's facts. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MeetingScreen(folder: File, onBack: () -> Unit, onRenamed: (File) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val revision by AppModel.revision.collectAsState()
    val job by AppModel.job.collectAsState()
    val queue by AppModel.queue.collectAsState()
    val meetings by AppModel.meetings.collectAsState()
    val data by produceState<MeetingData?>(null, folder, revision, meetings) {
        value = withContext(Dispatchers.IO) {
            MeetingData(AppModel.phoneState(folder), AppModel.transcript(folder),
                        AppModel.exporter.translations(folder).mapValues { runCatching { it.value.readText() }.getOrDefault("") })
        }
    }
    var tab by remember(folder) { mutableStateOf<String?>(null) }
    var menu by remember { mutableStateOf<String?>(null) }
    var renaming by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    var picking by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf<String?>(null) }
    val title = Texts.meetingTitle(folder.name)
    val running = job?.folder == folder
    val waiting = queue.any { it.folder == folder }
    val d = data

    fun share(kind: String) {
        busy = "Preparing…"
        scope.launch {
            val result = withContext(Dispatchers.IO) { runCatching { shareIntent(context, folder, kind) } }
            busy = null
            result.onSuccess { context.startActivity(it) }.onFailure { AppModel.message.value = "Share: ${it.message}" }
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(title = { Text(title) }, navigationIcon = { TextButton(onBack) { Text("Back") } })
        },
    ) { padding ->
        Column(Modifier.padding(padding).padding(horizontal = 16.dp).fillMaxSize()) {
            if (d == null) {
                Text("Loading…")
                return@Column
            }
            val phone = d.phone
            val document = d.document
            Text("${stampText(MeetingFolder.parse(folder.name)?.first ?: "")} · ${Texts.clock(phone?.recordedS ?: 0.0)} · " +
                     Texts.state(phone?.state ?: MeetingState.DONE, job?.takeIf { running }?.fraction),
                 style = MaterialTheme.typography.bodyMedium)
            if (running) job?.let { Banner(it.text) { TextButton({ AppModel.cancelJob() }) { Text("Stop") } } }
            busy?.let { Text(it) }
            // Actions
            Row(Modifier.horizontalScroll(rememberScrollState()).padding(vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                val canWork = !running && !waiting && phone?.state != MeetingState.RECORDING
                if (document == null && canWork && File(folder, MeetingFiles.AUDIO).isFile) {
                    Button({ AppModel.enqueue(Job(folder, Job.Kind.TRANSCRIBE)) }) {
                        Text(if (folder.resolve(MeetingFiles.CHECKPOINT).isDirectory) "Continue" else "Transcribe")
                    }
                }
                if (document != null) {
                    OutlinedButton({ picking = true }, enabled = canWork) { Text("Translate to…") }
                }
                if (File(folder, MeetingFiles.AUDIO).isFile) {
                    Box {
                        OutlinedButton({ menu = "again" }, enabled = canWork) {
                            Text(if (document != null) "Transcribe again with…" else "Transcribe with…")
                        }
                        DropdownMenu(menu == "again", { menu = null }) {
                            val installed = AppModel.models.installed()
                            for (m in AppModel.catalogue.models.filter { it.id in installed || it.bundled }) {
                                DropdownMenuItem(text = { Text(m.label) }, onClick = {
                                    menu = null
                                    AppModel.enqueue(Job(folder, Job.Kind.AGAIN, model = m.id))
                                })
                            }
                        }
                    }
                }
                Box {
                    OutlinedButton({ menu = "share" }, enabled = phone?.state != MeetingState.RECORDING) { Text("Share") }
                    DropdownMenu(menu == "share", { menu = null }) {
                        if (document != null) DropdownMenuItem(text = { Text("Text files") }, onClick = { menu = null; share("text") })
                        DropdownMenuItem(text = { Text("Audio (WAV)") }, onClick = { menu = null; share("audio") })
                        DropdownMenuItem(text = { Text("Smaller audio copy (M4A)") }, onClick = { menu = null; share("m4a") })
                        DropdownMenuItem(text = { Text("For the Mac app (zip)") }, onClick = { menu = null; share("mac") })
                    }
                }
                OutlinedButton({ renaming = true }, enabled = !running && phone?.state != MeetingState.RECORDING) { Text("Rename") }
                OutlinedButton({ deleting = true }, enabled = phone?.state != MeetingState.RECORDING) { Text("Delete") }
            }
            if (waiting && !running) Text("Waiting for the job ahead of it.", style = MaterialTheme.typography.bodySmall)
            // Tabs: the transcript, then one per translation.
            if (d.translations.isNotEmpty()) {
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    FilterChip(tab == null, { tab = null }, label = { Text("Transcript") })
                    for (name in d.translations.keys.sorted()) FilterChip(tab == name, { tab = name }, label = { Text(name) })
                }
            }
            LazyColumn(Modifier.fillMaxSize()) {
                item { Info(phone) }
                val text = tab?.let { d.translations[it] }
                if (text != null) {
                    items(text.lines().filter { it.isNotBlank() }) { Text(it, style = MaterialTheme.typography.bodyMedium) }
                } else if (document != null) {
                    val notes = document.lines.filter { it.isNote }
                    if (notes.isNotEmpty()) item {
                        Card(Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
                            Column(Modifier.padding(12.dp)) { for (n in notes) Text(Transcript.format(n), style = MaterialTheme.typography.bodySmall) }
                        }
                    }
                    items(document.lines.filter { !it.isNote }) { Text(Transcript.format(it), style = MaterialTheme.typography.bodyMedium) }
                } else {
                    item { Text("No transcript yet.", modifier = Modifier.padding(vertical = 8.dp)) }
                }
            }
        }
    }
    if (renaming) {
        var name by remember { mutableStateOf(MeetingFolder.parse(folder.name)?.second ?: "") }
        var error by remember { mutableStateOf<String?>(null) }
        AlertDialog(
            onDismissRequest = { renaming = false },
            title = { Text("Rename") },
            text = {
                OutlinedTextField(name, { name = it }, singleLine = true, isError = error != null,
                                  supportingText = { error?.let { Text(it) } })
            },
            confirmButton = {
                TextButton({
                    val stamp = MeetingFolder.parse(folder.name)?.first
                    error = AppModel.rename(folder, name)
                    if (error == null && stamp != null) {
                        renaming = false
                        onRenamed(File(folder.parentFile, MeetingFolder.name(stamp, name.trim().ifEmpty { null })))
                    }
                }) { Text("Rename") }
            },
            dismissButton = { TextButton({ renaming = false }) { Text("Cancel") } },
        )
    }
    if (deleting) {
        AlertDialog(
            onDismissRequest = { deleting = false },
            title = { Text("Delete the meeting?") },
            text = { Text(Texts.deleteText(title, d?.phone?.recordedS ?: 0.0, d?.translations?.size ?: 0)) },
            confirmButton = {
                TextButton({
                    deleting = false
                    AppModel.delete(folder)
                    onBack()
                }) { Text("Delete") }
            },
            dismissButton = { TextButton({ deleting = false }) { Text("Keep") } },
        )
    }
    if (picking) {
        val targets by produceState(emptyList<com.github.avza_bl.meetingtranscriber.core.Language>()) {
            value = withContext(Dispatchers.IO) { runCatching { AppModel.translator.available(AppModel.languages) }.getOrDefault(emptyList()) }
        }
        val downloaded by AppModel.translationModels.collectAsState()
        LanguagePicker(
            "Translate to", targets, emptyList(),
            "Each line is translated from its own language on the phone (ML Kit). Lines in a language ML Kit does not have keep their text; the file says how many.",
            marks = downloaded, markText = "(downloaded)",
            onDone = { codes ->
                picking = false
                val names = codes.mapNotNull { AppModel.languages.nameOf(it) }
                if (names.isNotEmpty()) AppModel.enqueue(Job(folder, Job.Kind.TRANSLATE, targets = names))
            },
            onDismiss = { picking = false },
        )
    }
}

@Composable
private fun Info(phone: PhoneState?) {
    phone ?: return
    Column(Modifier.padding(vertical = 8.dp)) {
        Field("Model", AppModel.label(phone.model))
        phone.jobs.lastOrNull()?.let { j ->
            val speed = j.rtf?.let { "%.2f × real time".format(java.util.Locale.ROOT, it) } ?: "only reused parts"
            Field("Last job", speed + (j.thermalMax?.let { ", thermal $it" } ?: ""))
        }
        phone.mic?.let { Field("Microphone", "${it.source}, ${it.route ?: "unknown route"}" + if (it.voiceProcessing) ", processing on" else "") }
        Field("Languages spoken", languageSummary(phone.spoken.mapNotNull { AppModel.languages.nameOf(it) }, "any"))
        if (phone.pauses.isNotEmpty()) {
            Field("Pauses", "${phone.pauses.size}, ${Texts.clock(phone.pauses.sumOf { it.lengthS })} in all")
        }
        if (phone.live) Field("Live", "yes")
    }
}

/** Prepares a share: the files, then the chooser. Runs off the main thread (a zip or an M4A takes seconds). */
private fun shareIntent(context: Context, folder: File, kind: String): android.content.Intent {
    val exporter = AppModel.exporter
    val share = File(context.cacheDir, "share").apply { mkdirs() }
    return when (kind) {
        "text" -> {
            val document = AppModel.transcript(folder) ?: error("no transcript")
            val existing = exporter.exported(folder).first
            val files = existing.ifEmpty { exporter.export(folder, document, audio = false) }
            Sharing.intent(context, files, "text/plain", "Share the transcript")
        }
        "audio" -> {
            val wav = exporter.audioFile(folder) ?: error("no audio")
            Sharing.intent(context, listOf(wav), "audio/wav", "Share the audio")
        }
        "m4a" -> {
            val stem = exporter.stem(folder)
            val out = File(share, "$stem.m4a")
            Sharing.smallerCopy(File(folder, MeetingFiles.AUDIO), out)
            Sharing.intent(context, listOf(out), "audio/mp4", "Share a smaller copy of the audio")
        }
        else -> {
            val zip = Exporter.macZip(folder, File(share, MeetingFolder.zipName(folder.name)))
            Sharing.intent(context, listOf(zip), "application/zip", "Send to the Mac")
        }
    }
}
