package com.github.avza_bl.meetingtranscriber.ui

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.RecordingUi
import com.github.avza_bl.meetingtranscriber.Texts
import com.github.avza_bl.meetingtranscriber.audio.Microphone
import com.github.avza_bl.meetingtranscriber.core.MeetingName
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Spec 4.1 screen 4: the settings of a new meeting and the Record button; while recording, the timer and controls. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RecordScreen(onBack: () -> Unit, onSpeedCheck: () -> Unit) {
    val recording by AppModel.recording.collectAsState()
    var wasRecording by remember { mutableStateOf(false) }
    LaunchedEffect(recording == null) {
        if (recording != null) wasRecording = true else if (wasRecording) onBack()   // Stop: back to the meetings
    }
    Scaffold(
        topBar = {
            TopAppBar(title = { Text(if (recording != null) "Recording" else "New recording") },
                      navigationIcon = { TextButton(onBack) { Text("Back") } })
        },
    ) { padding ->
        Column(Modifier.padding(padding).padding(horizontal = 16.dp).fillMaxSize()) {
            val r = recording
            if (r != null) Recording(r) else NewRecording(onSpeedCheck)
        }
    }
}

@Composable
private fun NewRecording(onSpeedCheck: () -> Unit) {
    val context = LocalContext.current
    val speed by AppModel.speed.collectAsState()
    var name by remember { mutableStateOf("") }
    var spoken by remember { mutableStateOf(AppModel.prefs.defaultSpoken) }
    var translateTo by remember { mutableStateOf(AppModel.prefs.defaultTranslate) }
    var limitH by remember { mutableFloatStateOf(AppModel.prefs.defaultLimitH.toFloat()) }
    val choice = speed?.choice
    var live by remember(choice) { mutableStateOf(choice?.liveDefault == true) }
    var picking by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    val targets by produceState(emptyList<com.github.avza_bl.meetingtranscriber.core.Language>()) {
        value = withContext(Dispatchers.IO) { runCatching { AppModel.translator.available(AppModel.languages) }.getOrDefault(emptyList()) }
    }
    val downloaded by AppModel.translationModels.collectAsState()
    val start = {
        error = AppModel.startRecording(name, spoken, translateTo, live, limitH.toInt())
    }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (Microphone.permitted(context)) start() else error = "The microphone is not allowed: Settings > Apps > Meeting Transcriber > Permissions > Microphone."
    }
    val problem = MeetingName.problem(MeetingName.clean(name))
    Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedTextField(
            name, { name = it }, label = { Text("Name (optional)") }, singleLine = true, isError = problem != null,
            supportingText = { problem?.let { Text(it) } }, modifier = Modifier.fillMaxWidth(),
        )
        Heading("Languages spoken")
        Text(languageSummary(spoken.mapNotNull { AppModel.languages.nameOf(it) }, "Any (recognised for each stretch of speech)"))
        OutlinedButton({ picking = "spoken" }) { Text("Choose") }
        Heading("Translate to")
        Text(languageSummary(translateTo, "No translation"))
        OutlinedButton({ picking = "translate" }, enabled = targets.isNotEmpty()) { Text("Choose") }
        Heading("Live transcription")
        val liveModel = choice?.liveModel
        Row(verticalAlignment = Alignment.CenterVertically) {
            Switch(live, { live = it }, enabled = liveModel != null)
            Text(
                "  " + when {
                    speed == null -> "Run the speed check first"
                    liveModel == null -> "Not available: this phone is too slow for it"
                    choice.liveDefault -> "Lines appear during the meeting"
                    else -> "Live with ${AppModel.label(liveModel)}: the transcript is then the live one"
                },
            )
        }
        if (speed == null) TextButton(onSpeedCheck) { Text("Speed check") }
        Heading("Recording limit: ${limitH.toInt()} h")
        Slider(limitH, { limitH = it }, valueRange = 1f..8f, steps = 6)
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        Button(
            onClick = {
                if (Microphone.permitted(context)) start() else ask.launch(buildList {
                    add(Manifest.permission.RECORD_AUDIO)
                    if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.POST_NOTIFICATIONS)
                }.toTypedArray())
            },
            enabled = problem == null,
            modifier = Modifier.fillMaxWidth().height(72.dp),
        ) { Text("Record", style = MaterialTheme.typography.headlineSmall) }
        Text("Model: ${AppModel.label(if (live) choice?.liveModel else AppModel.afterModel())}",
             style = MaterialTheme.typography.bodySmall)
    }
    when (picking) {
        "spoken" -> LanguagePicker(
            "Languages spoken", AppModel.languages.languages, spoken,
            "None chosen: any language, recognised for each stretch of speech. One: it is forced. Several: each stretch is one of them.",
            onDone = { spoken = it; picking = null }, onDismiss = { picking = null },
        )
        "translate" -> LanguagePicker(
            "Translate to", targets, translateTo.mapNotNull { AppModel.languages.codeOf(it) },
            "Translated on the phone after the transcript is done. A language not downloaded yet is downloaded then (on Wi-Fi unless mobile data is allowed).",
            marks = downloaded, markText = "(downloaded)",
            onDone = { codes -> translateTo = codes.mapNotNull { AppModel.languages.nameOf(it) }; picking = null },
            onDismiss = { picking = null },
        )
    }
}

@Composable
private fun Recording(r: RecordingUi) {
    val s = r.snapshot
    val listState = rememberLazyListState()
    val lines = r.liveUpdate?.lines ?: emptyList()
    LaunchedEffect(lines.size) { if (lines.isNotEmpty()) listState.animateScrollToItem(lines.size - 1) }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(r.title, style = MaterialTheme.typography.titleLarge)
        Text(Texts.clock(s.recordedS), style = MaterialTheme.typography.displayMedium)
        Text("of ${Texts.limitHours(s.limitS)}" + when {
            s.interrupted != null -> " · paused (${s.interrupted.text})"
            s.paused -> " · paused"
            else -> ""
        })
        LinearProgressIndicator({ s.level }, Modifier.fillMaxWidth())
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (s.paused && s.interrupted == null) {
                OutlinedButton({ AppModel.resumeRecording() }) { Text("Resume") }
            } else {
                OutlinedButton({ AppModel.pauseRecording() }, enabled = !s.paused) { Text("Pause") }
            }
            Button({ AppModel.stopRecording() }) { Text("Stop") }
            if (r.canExtend && s.limitS - s.recordedS <= 600) {
                OutlinedButton({ AppModel.extendRecording() }) { Text("Extend +1 h") }
            }
        }
        Text("You can lock the screen. Do not close the app from the app switcher.", style = MaterialTheme.typography.bodySmall)
        if (r.live) {
            Heading("Live transcript")
            r.liveNote?.let { Text(it, color = MaterialTheme.colorScheme.tertiary) }
            if (lines.isEmpty()) Text("The first lines come after the first pause in the speech.", style = MaterialTheme.typography.bodySmall)
            LazyColumn(state = listState, modifier = Modifier.fillMaxWidth().height(320.dp)) {
                items(lines) { line -> Text(Texts.line(line), style = MaterialTheme.typography.bodyMedium) }
            }
        }
    }
}
