package com.github.avza_bl.meetingtranscriber.ui

import androidx.activity.compose.BackHandler
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.core.RemeasureReason
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** The screens of spec 4.1. */
sealed interface Screen {
    data object FirstRun : Screen
    data class SpeedCheck(val auto: Boolean = false, val reasons: List<RemeasureReason> = emptyList()) : Screen
    data object Meetings : Screen
    data object Record : Screen
    data class Meeting(val folder: File) : Screen
    data object Settings : Screen
}

private var checkedThisLaunch = false

@Composable
fun AppRoot() {
    val recording by AppModel.recording.collectAsState()
    var screen by remember {
        mutableStateOf<Screen>(
            when {
                !AppModel.prefs.firstRunDone -> Screen.FirstRun
                AppModel.recording.value != null -> Screen.Record
                else -> Screen.Meetings
            },
        )
    }
    // Measure again (spec 1.7.4): when no measurement is stored, or the phone, Android, the engine, the catalogue or
    // the CPU variant changed; once each time the app starts, never during a recording.
    LaunchedEffect(Unit) {
        if (checkedThisLaunch || !AppModel.prefs.firstRunDone) return@LaunchedEffect
        checkedThisLaunch = true
        val reasons = withContext(Dispatchers.Default) { runCatching { AppModel.remeasureReasons() }.getOrDefault(emptyList()) }
        if (reasons.isNotEmpty() && AppModel.session == null && screen == Screen.Meetings) {
            screen = Screen.SpeedCheck(auto = true, reasons = reasons)
        }
    }
    val home = { screen = Screen.Meetings }
    BackHandler(enabled = screen != Screen.Meetings && screen != Screen.FirstRun) { home() }
    when (val s = screen) {
        Screen.FirstRun -> FirstRunScreen(onDone = {
            AppModel.prefs.firstRunDone = true
            checkedThisLaunch = true
            screen = Screen.SpeedCheck(auto = true)
        })
        is Screen.SpeedCheck -> SpeedCheckScreen(s.auto, s.reasons, onDone = home)
        Screen.Meetings -> MeetingsScreen(
            onRecord = { screen = Screen.Record },
            onOpen = { screen = Screen.Meeting(it) },
            onSettings = { screen = Screen.Settings },
            recording = recording != null,
        )
        Screen.Record -> RecordScreen(onBack = home, onSpeedCheck = { screen = Screen.SpeedCheck() })
        is Screen.Meeting -> MeetingScreen(s.folder, onBack = home, onRenamed = { screen = Screen.Meeting(it) })
        Screen.Settings -> SettingsScreen(onBack = home, onMeasure = { screen = Screen.SpeedCheck(auto = true) })
    }
}
