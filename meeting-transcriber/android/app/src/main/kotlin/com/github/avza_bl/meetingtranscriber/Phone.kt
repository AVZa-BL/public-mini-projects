package com.github.avza_bl.meetingtranscriber

import android.app.ActivityManager
import android.content.Context
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Debug
import android.os.PowerManager
import android.os.StatFs
import androidx.core.content.edit
import com.github.avza_bl.meetingtranscriber.audio.Microphone
import com.github.avza_bl.meetingtranscriber.core.SpeedContract
import com.github.avza_bl.meetingtranscriber.engine.SpeedProbe
import java.io.Closeable
import java.io.File

/** The user's settings (SharedPreferences "settings"). */
class Prefs(context: Context) {
    private val p: SharedPreferences = context.getSharedPreferences("settings", Context.MODE_PRIVATE)

    var firstRunDone: Boolean
        get() = p.getBoolean("first_run_done", false)
        set(v) = p.edit { putBoolean("first_run_done", v) }

    /** Model and translation downloads only on an unmetered network (spec section 9: on by default). */
    var wifiOnly: Boolean
        get() = p.getBoolean("wifi_only", true)
        set(v) = p.edit { putBoolean("wifi_only", v) }

    /** The default "Languages spoken" (codes); empty: any, recognised per chunk (as mt.py without --language). */
    var defaultSpoken: List<String>
        get() = p.getString("default_spoken", "")!!.split(",").filter { it.isNotEmpty() }
        set(v) = p.edit { putString("default_spoken", v.joinToString(",")) }

    /** The default "Translate to" (English names). */
    var defaultTranslate: List<String>
        get() = p.getString("default_translate", "")!!.split("|").filter { it.isNotEmpty() }
        set(v) = p.edit { putString("default_translate", v.joinToString("|")) }

    /** The default recording limit in hours (4; 1 to 8). */
    var defaultLimitH: Int
        get() = p.getInt("default_limit_h", 4).coerceIn(1, 8)
        set(v) = p.edit { putInt("default_limit_h", v.coerceIn(1, 8)) }

    /** Models loaded before on this phone (the speed check's first_load). */
    var loadedModels: Set<String>
        get() = p.getStringSet("loaded_models", emptySet())!!.toSet()
        set(v) = p.edit { putStringSet("loaded_models", v) }
}

/** What the app reads of the phone. */
class PhoneInfo(private val context: Context) : SpeedProbe {
    /** The device in notes and speed.json: "Google Pixel 8", the maker added when the model name lacks it. */
    val device: String = run {
        val maker = Build.MANUFACTURER.orEmpty().trim()
        val model = Build.MODEL.orEmpty().trim()
        if (maker.isEmpty() || model.startsWith(maker, ignoreCase = true)) model else "$maker $model"
    }

    val os: String get() = Build.VERSION.RELEASE.orEmpty()

    private val power = context.getSystemService(PowerManager::class.java)

    /** PowerManager.getCurrentThermalStatus() as a name of speed_contract.json (null when it cannot be read). */
    fun thermalStatus(): Int? = runCatching { power?.currentThermalStatus }.getOrNull()

    var contract: SpeedContract? = null

    override fun thermal(): String? = thermalStatus()?.let { s -> contract?.androidThermalState(s) }

    override fun lowPower(): Boolean? = power?.isPowerSaveMode

    override fun memoryMb(): Double = Debug.getNativeHeapAllocatedSize() / 1e6

    override fun totalRamBytes(): Long {
        val info = ActivityManager.MemoryInfo()
        context.getSystemService(ActivityManager::class.java)?.getMemoryInfo(info)
        return info.totalMem
    }

    override fun freeBytes(): Long = freeBytes(context.filesDir)

    fun freeBytes(dir: File): Long = runCatching { StatFs(dir.path).availableBytes }.getOrDefault(0L)

    /** An unmetered network (Wi-Fi, Ethernet) is up. */
    fun unmetered(): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return false
        val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
    }

    fun online(): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return false
        return cm.getNetworkCapabilities(cm.activeNetwork)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
    }

    /** The live figure's second microphone stream (spec 3.4): read into a discard buffer until closed. */
    override fun discardRecorder(): Closeable? {
        if (!Microphone.permitted(context)) return null
        val mic = try {
            Microphone.open(context)
        } catch (e: Exception) {
            return null
        }
        val running = java.util.concurrent.atomic.AtomicBoolean(true)
        val reader = Thread({
            while (running.get()) if (mic.read() == null) Thread.sleep(50)
        }, "discard-recorder").apply { start() }
        return Closeable {
            running.set(false)
            reader.join(2000)
            mic.close()
        }
    }
}
