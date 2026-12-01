package com.github.avza_bl.meetingtranscriber.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.BuildConfig
import com.github.avza_bl.meetingtranscriber.Texts
import com.github.avza_bl.meetingtranscriber.core.Language
import com.github.avza_bl.meetingtranscriber.engine.ENGINE_NAME
import com.github.avza_bl.meetingtranscriber.engine.VAD_NAME
import com.github.avza_bl.meetingtranscriber.engine.WhisperNative
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Spec 4.1 screen 6. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(onBack: () -> Unit, onMeasure: () -> Unit) {
    val speed by AppModel.speed.collectAsState()
    val meetings by AppModel.meetings.collectAsState()
    val scope = rememberCoroutineScope()
    var choosing by remember { mutableStateOf(false) }
    var picking by remember { mutableStateOf(false) }
    var spoken by remember { mutableStateOf(AppModel.prefs.defaultSpoken) }
    var limitH by remember { mutableFloatStateOf(AppModel.prefs.defaultLimitH.toFloat()) }
    var wifiOnly by remember { mutableStateOf(AppModel.prefs.wifiOnly) }
    var refresh by remember { mutableIntStateOf(0) }
    var working by remember { mutableStateOf<String?>(null) }
    var deleting by remember { mutableStateOf<com.github.avza_bl.meetingtranscriber.MeetingSummary?>(null) }
    val targets by produceState(emptyList<Language>()) {
        value = withContext(Dispatchers.IO) { runCatching { AppModel.translator.available(AppModel.languages) }.getOrDefault(emptyList()) }
    }
    val downloaded by AppModel.translationModels.collectAsState()
    LaunchedEffect(refresh) {
        AppModel.translationModels.value = withContext(Dispatchers.IO) { runCatching { AppModel.translator.downloaded() }.getOrDefault(emptySet()) }
    }
    val installed by produceState(emptySet<String>(), refresh) { value = withContext(Dispatchers.IO) { AppModel.models.installed() } }
    val about by produceState("") {
        value = withContext(Dispatchers.Default) {
            val variant = runCatching { AppModel.native() }.getOrDefault("")
            "CPU ${variant.ifEmpty { "none loaded" }}, ${AppModel.threads} threads\n" + runCatching { WhisperNative.systemInfo() }.getOrDefault("")
        }
    }
    fun work(label: String, block: () -> String?) {
        working = label
        scope.launch {
            val error = withContext(Dispatchers.IO) { runCatching { block() }.getOrElse { it.message ?: "failed" } }
            working = null
            refresh++
            if (error != null) AppModel.message.value = error
        }
    }
    Scaffold(topBar = { TopAppBar(title = { Text("Settings") }, navigationIcon = { TextButton(onBack) { Text("Back") } }) }) { padding ->
        Column(Modifier.padding(padding).padding(horizontal = 16.dp).fillMaxSize().verticalScroll(rememberScrollState())) {
            working?.let { Banner(it); LinearProgressIndicator(Modifier.fillMaxWidth()) }
            AppModel.message.collectAsState().value?.let { Banner(it) { TextButton({ AppModel.message.value = null }) { Text("OK") } } }

            Heading("Model")
            val choice = speed?.choice
            Field("After a meeting", AppModel.label(AppModel.afterModel()) + if (choice?.manual == true) " (chosen by you)" else "")
            Field("Live", choice?.liveModel?.let { AppModel.label(it) } ?: "not available")
            for (r in speed?.results ?: emptyList()) {
                Field(AppModel.label(r.model), if (r.error == null) Texts.rtf(r.rtf, r.rtfLive) else "not measured: ${r.error}")
            }
            speed?.let { Text("Measured ${it.measuredAt} with the ${if (it.clip == "own-voice") "own-voice" else "bundled"} clip",
                              style = MaterialTheme.typography.bodySmall) }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton({ choosing = true }) { Text("Choose the models") }
                OutlinedButton(onMeasure) { Text("Measure again") }
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Switch(wifiOnly, { wifiOnly = it; AppModel.prefs.wifiOnly = it })
                Text("  Download models and languages on Wi-Fi only")
            }

            Heading("Translation languages")
            Text("ML Kit on the phone, about 30 MB a language. English is used between two other languages.",
                 style = MaterialTheme.typography.bodySmall)
            for (lang in targets) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(lang.name + if (lang.code in downloaded) " (on the phone)" else "")
                    if (lang.code in downloaded) {
                        TextButton({ work("Removing ${lang.name}…") { AppModel.translator.delete(lang.code); null } }) { Text("Remove") }
                    } else {
                        TextButton({ work("Downloading ${lang.name}…") { AppModel.downloadTranslation(lang.code) } }) { Text("Download") }
                    }
                }
            }

            Heading("Defaults for a new recording")
            Field("Languages spoken", languageSummary(spoken.mapNotNull { AppModel.languages.nameOf(it) }, "any (recognised per stretch)"))
            OutlinedButton({ picking = true }) { Text("Choose") }
            Text("Recording limit: ${limitH.toInt()} h")
            Slider(limitH, { limitH = it; AppModel.prefs.defaultLimitH = it.toInt() }, valueRange = 1f..8f, steps = 6)

            Heading("Storage")
            for (m in AppModel.catalogue.models) {
                val on = m.id in installed
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(m.label + when {
                        m.bundled -> " (inside the app)"
                        on -> " (on the phone)"
                        else -> ""
                    })
                    if (!m.bundled) {
                        if (on) {
                            TextButton({ work("Deleting ${m.label}…") { AppModel.deleteModel(m.id); null } }) { Text("Delete") }
                        } else {
                            TextButton({ work("Downloading ${m.label}…") { AppModel.downloadModel(m.id) { _, _ -> } } }) { Text("Download") }
                        }
                    }
                }
            }
            val sizes by produceState(emptyMap<String, Long>(), meetings) {
                value = withContext(Dispatchers.IO) {
                    meetings.associate { m -> m.folder.path to m.folder.walkTopDown().filter { it.isFile }.sumOf { it.length() } }
                }
            }
            for (m in meetings) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("${m.title}, ${stampText(m.stamp)}: ${Texts.size(sizes[m.folder.path] ?: 0)}", modifier = Modifier.weight(1f))
                    TextButton({ deleting = m }) { Text("Delete") }
                }
            }
            Field("Free space", Texts.size(AppModel.phone.freeBytes()))

            Heading("About")
            Field("App", "${BuildConfig.VERSION_NAME} (build ${BuildConfig.VERSION_CODE})")
            Field("Engine", "$ENGINE_NAME, $VAD_NAME")
            Field("Models", "ggerganov/whisper.cpp at ${AppModel.catalogue.revision.take(12)}")
            Field("Phone", AppModel.deviceSummary())
            Text(about, style = MaterialTheme.typography.bodySmall)

            Heading("Licences")
            Text(LICENCES, style = MaterialTheme.typography.bodySmall)
            HorizontalDivider(Modifier.padding(vertical = 16.dp))
        }
    }
    if (choosing) ModelChoiceDialog(onDismiss = { choosing = false })
    deleting?.let { m ->
        AlertDialog(
            onDismissRequest = { deleting = null },
            title = { Text("Delete the meeting?") },
            text = { Text(Texts.deleteText(m.title, m.lengthS, m.translations)) },
            confirmButton = { TextButton({ AppModel.delete(m.folder); deleting = null }) { Text("Delete") } },
            dismissButton = { TextButton({ deleting = null }) { Text("Keep") } },
        )
    }
    if (picking) LanguagePicker(
        "Languages spoken", AppModel.languages.languages, spoken,
        "The default for a new recording. None chosen: any language, recognised for each stretch of speech.",
        onDone = { spoken = it; AppModel.prefs.defaultSpoken = it; picking = false }, onDismiss = { picking = false },
    )
}

private const val LICENCES =
    "whisper.cpp and ggml: MIT licence (The ggml authors).\n" +
        "Whisper models (ggerganov/whisper.cpp on Hugging Face): MIT licence; the weights are OpenAI's Whisper, MIT licence.\n" +
        "Silero VAD 6.2.0 (ggml-org/whisper-vad on Hugging Face): MIT licence.\n" +
        "ML Kit translation: Google's ML Kit terms (developers.google.com/ml-kit/terms).\n" +
        "Jetpack Compose and AndroidX: Apache licence 2.0."

/** The override (spec 4.1): the model for transcribing after a meeting and the live model, among those on the phone. */
@Composable
fun ModelChoiceDialog(onDismiss: () -> Unit) {
    val installed = remember { AppModel.models.installed() }
    val models = AppModel.catalogue.models.filter { it.bundled || it.id in installed }
    val results = AppModel.speed.value?.results ?: emptyList()
    var after by remember { mutableStateOf(AppModel.afterModel()) }
    var live by remember { mutableStateOf(AppModel.choice.liveModel) }
    fun figures(id: String) = results.firstOrNull { it.model == id && it.error == null }?.let { " · " + Texts.rtf(it.rtf, it.rtfLive) } ?: ""
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Models") },
        text = {
            Column {
                Text("After a meeting", style = MaterialTheme.typography.titleSmall)
                for (m in models) {
                    Row(Modifier.selectable(after == m.id) { after = m.id }, verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(after == m.id, { after = m.id })
                        Text(m.label + figures(m.id), style = MaterialTheme.typography.bodySmall)
                    }
                }
                Text("Live", style = MaterialTheme.typography.titleSmall, modifier = Modifier.padding(top = 8.dp))
                Row(Modifier.selectable(live == null) { live = null }, verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(live == null, { live = null })
                    Text("No live transcription", style = MaterialTheme.typography.bodySmall)
                }
                for (m in models) {
                    Row(Modifier.selectable(live == m.id) { live = m.id }, verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(live == m.id, { live = m.id })
                        Text(m.label + figures(m.id), style = MaterialTheme.typography.bodySmall)
                    }
                }
                Text("Models not on the phone are downloaded in Settings > Storage.", style = MaterialTheme.typography.bodySmall)
            }
        },
        confirmButton = {
            TextButton({
                AppModel.setChoice(after, live)
                onDismiss()
            }) { Text("Use these") }
        },
        dismissButton = { TextButton(onDismiss) { Text("Cancel") } },
    )
}
