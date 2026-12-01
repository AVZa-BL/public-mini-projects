package com.github.avza_bl.meetingtranscriber.ui

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.audio.Microphone

/** Spec 4.1 screen 1: what the app does, the microphone and notification permissions, the battery setting. */
@Composable
fun FirstRunScreen(onDone: () -> Unit) {
    val context = LocalContext.current
    var micAllowed by remember { mutableStateOf(Microphone.permitted(context)) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        micAllowed = Microphone.permitted(context)
    }
    Surface(Modifier.fillMaxSize()) {
        Column(
            Modifier.safeDrawingPadding().padding(24.dp).verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text("Meeting Transcriber", style = MaterialTheme.typography.headlineSmall)
            Text("• Records a meeting in the room with this phone's microphone.")
            Text("• Transcribes it on the phone; every line says which language was spoken.")
            Text(
                "• Audio and transcripts never leave the phone unless you share them. The larger speech models " +
                    "and the translation languages are downloaded.",
            )
            Text(
                "• Translation uses Google's ML Kit, which sends Google diagnostics and usage data, such as the phone " +
                    "model, the languages and the size of the text translated " +
                    "(developers.google.com/ml-kit/android-data-disclosure).",
            )
            Text("• Phone calls cannot be recorded: Android does not let an app hear the other side of a call.")
            Heading("1. Microphone and notifications")
            Text(if (micAllowed) "The microphone is allowed." else "The app needs the microphone to record.")
            Button(
                onClick = {
                    val wanted = buildList {
                        add(Manifest.permission.RECORD_AUDIO)
                        if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.POST_NOTIFICATIONS)
                    }
                    ask.launch(wanted.toTypedArray())
                },
                enabled = !micAllowed,
            ) { Text("Allow the microphone and notifications") }
            Heading("2. Battery")
            Text(
                "So that a long recording or transcription is not stopped with the screen off, set the battery use to " +
                    "Unrestricted: Settings > Apps > Meeting Transcriber > App battery usage > Unrestricted. Some phone " +
                    "makers add their own battery saver, which may still stop the app.",
            )
            OutlinedButton({
                context.startActivity(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
            }) { Text("Open the app's settings") }
            Heading("3. Speed check")
            Text(
                "Next, the app measures how fast this phone transcribes, starting with the small model inside the app, " +
                    "and chooses the model. Larger models are downloaded on Wi-Fi only.",
            )
            Button(onDone, modifier = Modifier.fillMaxWidth()) { Text("Start the speed check") }
        }
    }
}
