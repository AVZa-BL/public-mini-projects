package com.github.avza_bl.meetingtranscriber.audio

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AudioEffect
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import androidx.core.content.ContextCompat
import java.io.Closeable

/**
 * The phone's microphone as the meetings use it (spec 3.1 and 3.3): AudioRecord, mono 16-bit PCM at 16 kHz; the source
 * UNPROCESSED when the phone says it supports it (AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED), else
 * VOICE_RECOGNITION; never VOICE_COMMUNICATION; no noise suppression, gain control or echo cancelling (an effect the
 * phone put on the stream by itself is switched off, and [voiceProcessing] says whether one stayed on). A phone whose
 * microphone does not open at 16 kHz is opened at 48 kHz and converted ([Decimator3]).
 */
class Microphone private constructor(
    val record: AudioRecord,
    /** "UNPROCESSED" or "VOICE_RECOGNITION": phone.json mic.source and the transcript's microphone note. */
    val sourceName: String,
    val sampleRate: Int,
    private val effects: List<AudioEffect>,
    val voiceProcessing: Boolean,
) : Closeable {
    private val decimator = if (sampleRate == 48000) Decimator3() else null
    private val raw = ShortArray(if (sampleRate == 48000) 4800 else 1600)

    /** Reads about 100 ms; returns 16 kHz samples, or null with the AudioRecord error code in [lastError]. */
    fun read(): ShortArray? {
        val n = record.read(raw, 0, raw.size)
        if (n < 0) {
            lastError = n
            return null
        }
        lastError = 0
        return decimator?.process(raw, n) ?: raw.copyOf(n)
    }

    var lastError = 0
        private set

    /** Whether the system silences this stream now (another app or a call has the microphone; API 29). */
    val silenced: Boolean get() = record.activeRecordingConfiguration?.isClientSilenced == true

    /** The input in use, as a name: "Built-in microphone", "Wired headset" ... */
    val route: String get() = describe(record.routedDevice) + if (sampleRate == 16000) "" else ", $sampleRate Hz converted to 16 kHz"

    override fun close() {
        try {
            record.stop()
        } catch (_: IllegalStateException) {
        }
        record.release()
        for (e in effects) e.release()
    }

    companion object {
        const val RATE = 16000

        fun permitted(context: Context) =
            ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

        fun unprocessedSupported(context: Context): Boolean {
            val am = context.getSystemService(AudioManager::class.java)
            return am?.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        }

        /** Opens and starts the microphone; throws SecurityException without the permission, IllegalStateException
         *  when it does not open. */
        fun open(context: Context): Microphone {
            if (!permitted(context)) throw SecurityException("no microphone permission")
            val unprocessed = unprocessedSupported(context)
            val source = if (unprocessed) MediaRecorder.AudioSource.UNPROCESSED else MediaRecorder.AudioSource.VOICE_RECOGNITION
            val name = if (unprocessed) "UNPROCESSED" else "VOICE_RECOGNITION"
            for (rate in intArrayOf(RATE, 48000)) {
                val record = build(context, source, rate) ?: continue
                try {
                    record.startRecording()
                } catch (e: IllegalStateException) {
                    record.release()
                    continue
                }
                if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                    record.release()
                    continue
                }
                val effects = ArrayList<AudioEffect>()
                var stayedOn = false
                fun quiet(effect: AudioEffect?) {
                    effect ?: return
                    effects.add(effect)
                    if (effect.enabled) {
                        effect.enabled = false
                        if (effect.enabled) stayedOn = true
                    }
                }
                val session = record.audioSessionId
                if (NoiseSuppressor.isAvailable()) quiet(NoiseSuppressor.create(session))
                if (AutomaticGainControl.isAvailable()) quiet(AutomaticGainControl.create(session))
                if (AcousticEchoCanceler.isAvailable()) quiet(AcousticEchoCanceler.create(session))
                return Microphone(record, name, rate, effects, stayedOn)
            }
            throw IllegalStateException("the microphone did not open")
        }

        private fun build(context: Context, source: Int, rate: Int): AudioRecord? {
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                throw SecurityException("no microphone permission")
            }
            val min = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            if (min <= 0) return null
            // About 10 s (16-bit mono), so a write that stalls the recorder's thread (the WAV file is flushed to the
            // disk every 5 s on it) does not overrun the buffer and drop samples. The buffer comes from the audio
            // server's shared memory for the app, 1 MB on a low-memory phone (AOSP AudioFlinger
            // kMinimumClientSharedHeapSizeBytes): when it does not fit, about 1 s as before.
            for (bytes in intArrayOf(maxOf(min * 2, rate * 2 * 10), maxOf(min * 2, rate * 2))) {
                val record = try {
                    AudioRecord.Builder()
                        .setAudioSource(source)
                        .setAudioFormat(
                            AudioFormat.Builder().setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build(),
                        )
                        .setBufferSizeInBytes(bytes)
                        .build()
                } catch (e: UnsupportedOperationException) {
                    continue
                } catch (e: IllegalArgumentException) {
                    continue
                }
                if (record.state == AudioRecord.STATE_INITIALIZED) return record
                record.release()
            }
            return null
        }

        fun describe(device: AudioDeviceInfo?): String {
            device ?: return "Microphone"
            val kind = when (device.type) {
                AudioDeviceInfo.TYPE_BUILTIN_MIC -> "Built-in microphone"
                AudioDeviceInfo.TYPE_WIRED_HEADSET -> "Wired headset"
                AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_ACCESSORY ->
                    "USB microphone"
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "Bluetooth headset"
                AudioDeviceInfo.TYPE_TELEPHONY -> "Telephony"
                else -> "Microphone (type ${device.type})"
            }
            val product = device.productName?.toString()?.trim().orEmpty()
            return if (device.type == AudioDeviceInfo.TYPE_BUILTIN_MIC || product.isEmpty()) kind else "$kind ($product)"
        }
    }
}
