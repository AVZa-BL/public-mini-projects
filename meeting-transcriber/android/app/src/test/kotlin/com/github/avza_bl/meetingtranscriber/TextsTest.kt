package com.github.avza_bl.meetingtranscriber

import com.github.avza_bl.meetingtranscriber.core.MeetingState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The notification and screen texts that hold numbers. */
class TextsTest {
    @Test
    fun titlesAndClocks() {
        assertEquals("weekly call", Texts.meetingTitle("20261129-140500-weekly call"))
        assertEquals("Recording", Texts.meetingTitle("20261129-140500"))
        assertEquals("0:05:07", Texts.clock(307.9))
        assertEquals("8:00:00", Texts.clock(28800.0))
    }

    @Test
    fun timeLeft() {
        assertNull(Texts.eta(null))
        assertNull(Texts.eta(Double.NaN))
        assertEquals("less than a minute left", Texts.eta(59.0))
        assertEquals("about 3 min left", Texts.eta(150.0))
        assertEquals("about 1 h 20 min left", Texts.eta(4800.0))
    }

    @Test
    fun theJobNotification() {
        assertEquals("Transcribing weekly: 42 %, about 3 min left", Texts.jobText("weekly", "Transcribing", 0.424, 170.0))
        assertEquals("Waiting for the speech engine: weekly", Texts.jobText("weekly", "Waiting for the speech engine:", null, null))
        assertEquals("Translating to German: weekly: 100 %", Texts.jobText("weekly", "Translating to German:", 1.0, null))
    }

    @Test
    fun theRecordingNotification() {
        assertEquals("Recorded 0:12:34 of 4 h", Texts.recordingText(754.0, 14400.0, false, null))
        assertEquals("Paused at 0:12:34", Texts.recordingText(754.0, 14400.0, true, null))
        assertEquals("Paused (phone call) at 0:12:34", Texts.recordingText(754.0, 14400.0, true, "phone call"))
        assertEquals("4.5 h", Texts.limitHours(16200.0))
    }

    @Test
    fun theMeetingsList() {
        assertEquals("Transcribing 42 %", Texts.state(MeetingState.TRANSCRIBING, 0.42))
        assertEquals("Unfinished", Texts.state(MeetingState.UNFINISHED, null))
        assertEquals("0.19 × real time (live 0.23)", Texts.rtf(0.19, 0.23))
        assertEquals("0.80 × real time", Texts.rtf(0.8, null))
        assertEquals("60 MB", Texts.size(59_707_625))
        assertEquals("1.2 GB", Texts.size(1_160_000_000))
        assertEquals(
            "Delete “weekly”? This deletes its recording (1:00:00), its transcript, 2 translations from this phone. " +
                "Files you shared stay where you sent them.",
            Texts.deleteText("weekly", 3600.0, 2),
        )
    }
}
