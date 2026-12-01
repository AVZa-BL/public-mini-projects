package com.github.avza_bl.meetingtranscriber.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.MeetingSummary
import com.github.avza_bl.meetingtranscriber.Texts
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import java.io.File
import kotlinx.coroutines.launch

/** Spec 4.1 screen 3: the meetings, newest first; swipe to delete; a new recording; a banner while a job runs. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MeetingsScreen(onRecord: () -> Unit, onOpen: (File) -> Unit, onSettings: () -> Unit, recording: Boolean) {
    val meetings by AppModel.meetings.collectAsState()
    val job by AppModel.job.collectAsState()
    val queue by AppModel.queue.collectAsState()
    val message by AppModel.message.collectAsState()
    val stepDown by AppModel.stepDown.collectAsState()
    var deleting by remember { mutableStateOf<MeetingSummary?>(null) }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Meetings") },
                actions = { TextButton(onSettings) { Text("Settings") } },
            )
        },
        floatingActionButton = {
            ExtendedFloatingActionButton(onClick = onRecord) { Text(if (recording) "Recording…" else "New recording") }
        },
    ) { padding ->
        Column(Modifier.padding(padding).padding(horizontal = 16.dp).fillMaxSize()) {
            job?.let { Banner(it.text) { TextButton({ AppModel.cancelJob() }) { Text("Stop") } } }
            if (queue.isNotEmpty() && job == null) {
                Banner("${queue.size} job${if (queue.size == 1) "" else "s"} waiting. They start when the app is open.") {
                    TextButton({ AppModel.kick() }) { Text("Start now") }
                }
            }
            stepDown?.let { offer ->
                Banner("This phone is slower than measured. Use ${AppModel.label(offer.to)} for the rest? " +
                       "It applies from the next transcription.") {
                    TextButton({ AppModel.stepDown.value = null }) { Text("No") }
                    TextButton({
                        AppModel.setChoice(offer.to, AppModel.choice.liveModel?.takeIf { it != offer.from } )
                        AppModel.stepDown.value = null
                    }) { Text("Use ${AppModel.label(offer.to)}") }
                }
            }
            message?.let { Banner(it) { TextButton({ AppModel.message.value = null }) { Text("OK") } } }
            if (meetings.isEmpty()) {
                Text("No meetings yet. Press New recording to record one.", modifier = Modifier.padding(top = 24.dp))
            }
            LazyColumn(Modifier.fillMaxSize()) {
                items(meetings, key = { it.folder.path }) { m ->
                    MeetingRow(m, job?.takeIf { it.folder == m.folder }?.fraction, m.folder in queue.map { it.folder },
                               onOpen = { onOpen(m.folder) }, onDelete = { deleting = m })
                    HorizontalDivider()
                }
            }
        }
    }
    deleting?.let { m ->
        AlertDialog(
            onDismissRequest = { deleting = null },
            title = { Text("Delete the meeting?") },
            text = { Text(Texts.deleteText(m.title, m.lengthS, m.translations)) },
            confirmButton = {
                TextButton({
                    AppModel.delete(m.folder)
                    deleting = null
                }) { Text("Delete") }
            },
            dismissButton = { TextButton({ deleting = null }) { Text("Keep") } },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MeetingRow(m: MeetingSummary, fraction: Double?, queued: Boolean, onOpen: () -> Unit, onDelete: () -> Unit) {
    val state = rememberSwipeToDismissBoxState()
    val scope = rememberCoroutineScope()
    SwipeToDismissBox(
        state = state,
        enableDismissFromStartToEnd = false,
        gesturesEnabled = m.state != MeetingState.RECORDING,
        onDismiss = {
            onDelete()
            scope.launch { state.reset() }
        },
        backgroundContent = {
            Box(
                Modifier.fillMaxSize().background(MaterialTheme.colorScheme.errorContainer).padding(horizontal = 16.dp),
                contentAlignment = Alignment.CenterEnd,
            ) { Text("Delete", color = MaterialTheme.colorScheme.onErrorContainer) }
        },
    ) {
        Row(
            Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface).clickable(onClick = onOpen)
                .padding(vertical = 12.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(Modifier.weight(1f)) {
                Text(m.title, style = MaterialTheme.typography.titleMedium)
                Text("${stampText(m.stamp)} · ${Texts.clock(m.lengthS)}" +
                         if (m.languages.isEmpty()) "" else " · " + m.languages.take(4).joinToString(" "),
                     style = MaterialTheme.typography.bodySmall)
            }
            Text(if (queued && m.state != MeetingState.TRANSCRIBING) "Waiting" else Texts.state(m.state, fraction),
                 style = MaterialTheme.typography.labelLarge)
        }
    }
}
