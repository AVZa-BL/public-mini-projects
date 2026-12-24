package com.github.avza_bl.meetingtranscriber.ui

import android.os.Build
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.github.avza_bl.meetingtranscriber.core.Language
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

@Composable
fun AppTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val context = LocalContext.current
    val colors = when {
        Build.VERSION.SDK_INT >= 31 && dark -> dynamicDarkColorScheme(context)
        Build.VERSION.SDK_INT >= 31 -> dynamicLightColorScheme(context)
        dark -> darkColorScheme()
        else -> lightColorScheme()
    }
    MaterialTheme(colorScheme = colors, content = content)
}

/** A section heading. */
/**
 * One line of a transcript as its file has it. A doubtful line (Doubt.mark: Whisper may have made it up) is greyed;
 * its text carries the mark, `[doubtful: signs]`, which names why, for a screen reader too. [text]: the line as written
 * (a translation file's line); the line's own text is read back from it.
 */
@Composable
fun TranscriptText(line: TranscriptLine?, text: String = line?.let(Transcript::format) ?: "") {
    val doubtful = (line ?: Transcript.parse(text).singleOrNull())?.doubtful == true
    Text(
        text,
        style = MaterialTheme.typography.bodyMedium,
        color = if (doubtful) MaterialTheme.colorScheme.onSurface.copy(alpha = DOUBTFUL_ALPHA) else Color.Unspecified,
    )
}

/** How much of the text colour a doubtful line keeps: grey, still readable. */
const val DOUBTFUL_ALPHA = 0.5f

@Composable
fun Heading(text: String) {
    Text(text, style = MaterialTheme.typography.titleMedium, modifier = Modifier.padding(top = 16.dp, bottom = 4.dp))
}

/** A notice across the top of a screen (a running job, a message), with optional buttons. */
@Composable
fun Banner(text: String, actions: @Composable () -> Unit = {}) {
    Card(
        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer),
    ) {
        Column(Modifier.padding(12.dp)) {
            Text(text, style = MaterialTheme.typography.bodyMedium)
            Row(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) { actions() }
        }
    }
}

/** A label and its value on one row. */
@Composable
fun Field(label: String, value: String) {
    Row(Modifier.fillMaxWidth().padding(vertical = 2.dp)) {
        Text(label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.width(140.dp))
        Text(value, style = MaterialTheme.typography.bodyMedium)
    }
}

/** The names of languages for a summary line: "Any (recognised per chunk)" when none is chosen. */
fun languageSummary(names: List<String>, none: String): String = if (names.isEmpty()) none else names.joinToString(", ")

/** Picks languages from a list (the 100 Whisper languages, or the translation targets), with a search field. */
@Composable
fun LanguagePicker(
    title: String,
    languages: List<Language>,
    chosen: List<String>,
    note: String,
    marks: Set<String> = emptySet(),
    markText: String = "",
    onDone: (List<String>) -> Unit,
    onDismiss: () -> Unit,
) {
    var picked by remember { mutableStateOf(chosen.toSet()) }
    var query by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            Column {
                Text(note, style = MaterialTheme.typography.bodySmall)
                Spacer(Modifier.padding(4.dp))
                OutlinedTextField(query, { query = it }, label = { Text("Search") }, singleLine = true,
                                  modifier = Modifier.fillMaxWidth())
                LazyColumn(Modifier.heightIn(max = 360.dp)) {
                    val shown = languages.filter { query.isBlank() || it.name.contains(query.trim(), ignoreCase = true) }
                    items(shown, key = { it.code }) { lang ->
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier.fillMaxWidth().clickable {
                                picked = if (lang.code in picked) picked - lang.code else picked + lang.code
                            },
                        ) {
                            Checkbox(lang.code in picked, { on -> picked = if (on) picked + lang.code else picked - lang.code })
                            Text(lang.name + if (lang.code in marks) " $markText" else "")
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton({ onDone(languages.filter { it.code in picked }.map { it.code }) }) { Text("Done") }
        },
        dismissButton = {
            TextButton({ picked = emptySet() }) { Text("Clear") }
        },
    )
}

/** "29 Nov 2026, 14:05" from a folder stamp "20261129-140500". */
fun stampText(stamp: String): String = try {
    val t = LocalDateTime.parse(stamp, DateTimeFormatter.ofPattern("uuuuMMdd-HHmmss"))
    t.format(DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT))
} catch (_: Exception) {
    stamp
}
