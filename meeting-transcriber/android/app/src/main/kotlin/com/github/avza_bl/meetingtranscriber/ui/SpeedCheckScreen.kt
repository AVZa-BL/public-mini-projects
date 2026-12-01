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
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.Texts
import com.github.avza_bl.meetingtranscriber.core.RemeasureReason
import com.github.avza_bl.meetingtranscriber.engine.SpeedStage

/** Spec 4.1 screen 2: the ladder, Wi-Fi only, the clip, one row per model, the choice at the end. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SpeedCheckScreen(auto: Boolean, reasons: List<RemeasureReason>, onDone: () -> Unit) {
    val ui by AppModel.speedCheck.collectAsState()
    val speed by AppModel.speed.collectAsState()
    var wifiOnly by remember { mutableStateOf(AppModel.prefs.wifiOnly) }
    var ownVoice by remember { mutableStateOf(false) }
    var changing by remember { mutableStateOf(false) }
    // Opened to measure (first run, Measure again, a changed phone): it starts by itself, once per opening.
    LaunchedEffect(Unit) {
        if (auto && !AppModel.speedCheck.value.running) AppModel.startSpeedCheck(ownVoice = false)
    }
    Scaffold(topBar = { TopAppBar(title = { Text("Speed check") }) }) { padding ->
        Column(
            Modifier.padding(padding).padding(horizontal = 16.dp).fillMaxSize().verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (reasons.isNotEmpty() && reasons != listOf(RemeasureReason.NO_MEASUREMENT)) {
                Banner("Measuring again: " + reasons.joinToString(", ") { reasonText(it) } + " changed.")
            }
            Text(
                "Each model transcribes a 30 s clip (English, German and Russian) three times; the slower of the last " +
                    "two counts. Then once more while the microphone runs, for live transcription.",
                style = MaterialTheme.typography.bodySmall,
            )
            Row(verticalAlignment = Alignment.CenterVertically) {
                Switch(wifiOnly, { wifiOnly = it; AppModel.prefs.wifiOnly = it }, enabled = !ui.running)
                Text("  Download on Wi-Fi only")
            }
            Row(Modifier.selectable(!ownVoice, enabled = !ui.running) { ownVoice = false }, verticalAlignment = Alignment.CenterVertically) {
                RadioButton(!ownVoice, { ownVoice = false }, enabled = !ui.running)
                Text("The clip inside the app")
            }
            Row(Modifier.selectable(ownVoice, enabled = !ui.running) { ownVoice = true }, verticalAlignment = Alignment.CenterVertically) {
                RadioButton(ownVoice, { ownVoice = true }, enabled = !ui.running)
                Text("Use my own voice (30 s): talk after pressing Start")
            }
            ui.ownVoiceS?.let { s ->
                Text("Recording your voice: ${s.toInt()} of 30 s")
                LinearProgressIndicator({ (s / 30.0).toFloat() }, Modifier.fillMaxWidth())
            }
            Heading("Models")
            for (m in AppModel.catalogue.models) {
                val stage = ui.rows[m.id]
                val stored = speed?.results?.firstOrNull { it.model == m.id }
                Column(Modifier.padding(vertical = 4.dp)) {
                    Text(m.label + if (m.bundled) " (inside the app)" else "", style = MaterialTheme.typography.bodyLarge)
                    Text(rowText(stage, stored?.let { if (it.error == null) Texts.rtf(it.rtf, it.rtfLive) else "not measured: ${it.error}" }),
                         style = MaterialTheme.typography.bodyMedium)
                    when (stage) {
                        is SpeedStage.Downloading ->
                            LinearProgressIndicator({ if (stage.total > 0) stage.bytes.toFloat() / stage.total else 0f }, Modifier.fillMaxWidth())
                        is SpeedStage.Measuring ->
                            LinearProgressIndicator({ stage.pass.toFloat() / (stage.passes + 1) }, Modifier.fillMaxWidth())
                        SpeedStage.Preparing, SpeedStage.MeasuringLive -> LinearProgressIndicator(Modifier.fillMaxWidth())
                        else -> {}
                    }
                }
            }
            ui.message?.let { Banner(it) }
            val choice = speed?.choice
            if (!ui.running && choice?.afterModel != null) {
                Heading("Result")
                Text("Chosen: ${AppModel.label(choice.afterModel)}" + if (choice.slow) " (slow on this phone)" else "")
                Text("Live transcription: " + when {
                    choice.liveModel == null -> "not available on this phone"
                    choice.liveDefault -> "available"
                    else -> "available with ${AppModel.label(choice.liveModel)}"
                })
                if (choice.hot) Text("The phone was hot while measuring: the figures may be low.", style = MaterialTheme.typography.bodySmall)
                TextButton({ changing = true }) { Text("Change the models") }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(vertical = 12.dp)) {
                if (ui.running) {
                    OutlinedButton({ AppModel.cancelSpeedCheck() }) { Text("Cancel") }
                } else {
                    OutlinedButton({ AppModel.startSpeedCheck(ownVoice) }) { Text(if (ui.finished || speed != null) "Measure again" else "Start") }
                    Button(onDone) { Text("Done") }
                }
            }
        }
    }
    if (changing) ModelChoiceDialog(onDismiss = { changing = false })
}

private fun reasonText(r: RemeasureReason) = when (r) {
    RemeasureReason.NO_MEASUREMENT -> "no measurement"
    RemeasureReason.DEVICE -> "the phone"
    RemeasureReason.OS -> "the Android version"
    RemeasureReason.ENGINE -> "the speech engine"
    RemeasureReason.CATALOGUE -> "the model list"
    RemeasureReason.COMPUTE -> "the processor setup"
}

private fun rowText(stage: SpeedStage?, stored: String?): String = when (stage) {
    null -> stored ?: "not measured yet"
    is SpeedStage.Downloading -> "Downloading ${Texts.size(stage.bytes)} / ${Texts.size(stage.total)}"
    SpeedStage.Preparing -> "Preparing (one time)"
    is SpeedStage.Measuring -> "Measuring ${stage.pass}/${stage.passes}"
    SpeedStage.MeasuringLive -> "Measuring with the microphone on"
    is SpeedStage.Done -> Texts.rtf(stage.result.rtf, stage.result.rtfLive)
    is SpeedStage.NotMeasured -> "Not measured: ${stage.why}"
}
