package com.github.avza_bl.meetingtranscriber

import android.app.Application
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import com.github.avza_bl.meetingtranscriber.ui.AppRoot
import com.github.avza_bl.meetingtranscriber.ui.AppTheme

/** The process: notification channels, the app model, the repair of a recording cut short. */
class MeetingTranscriberApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Notifications.createChannels(this)
        AppModel.init(this)
    }
}

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent { AppTheme { AppRoot() } }
    }

    override fun onResume() {
        super.onResume()
        AppModel.refreshMeetings()
        AppModel.kick()                    // jobs that could not start while the app was in the background
    }
}
