package app.hermes.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.height as h
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.core.copyToClipboard
import kotlinx.coroutines.delay

/**
 * Lightweight block-level Markdown renderer: headings, paragraphs, bullet / numbered lists,
 * block quotes, rules, fenced code blocks and pipe tables, with inline bold, italic, `code`
 * and links.
 */
sealed class MDBlock {
    data class Heading(val level: Int, val text: String) : MDBlock()
    data class Paragraph(val text: String) : MDBlock()
    data class Bullet(val items: List<String>) : MDBlock()
    data class Numbered(val items: List<String>, val start: Int) : MDBlock()
    data class Quote(val text: String) : MDBlock()
    data class Code(val lang: String, val body: String) : MDBlock()
    data class Table(val rows: List<List<String>>) : MDBlock()
    data object Rule : MDBlock()
}

object MarkdownParser {
    private val tableSep = Regex("^\\|?\\s*:?-+")
    private val numbered = Regex("^(\\d{1,3})[.)] ")

    fun parse(src: String): List<MDBlock> {
        val blocks = ArrayList<MDBlock>()
        val lines = src.replace("\r\n", "\n").split("\n")
        var i = 0
        val para = ArrayList<String>()
        fun flush() { if (para.isNotEmpty()) { blocks.add(MDBlock.Paragraph(para.joinToString("\n"))); para.clear() } }

        while (i < lines.size) {
            val line = lines[i]
            val t = line.trim()
            if (t.startsWith("```") || t.startsWith("~~~")) {
                flush()
                val fence = t.take(3)
                val lang = t.drop(3).trim()
                val body = ArrayList<String>()
                i++
                while (i < lines.size && !lines[i].trim().startsWith(fence)) { body.add(lines[i]); i++ }
                blocks.add(MDBlock.Code(lang, body.joinToString("\n")))
                i++
                continue
            }
            if (t.isEmpty()) { flush(); i++; continue }
            if (t == "---" || t == "***" || t == "___") { flush(); blocks.add(MDBlock.Rule); i++; continue }
            heading(t)?.let { flush(); blocks.add(it); i++; Unit } ?: run {
                if (t.startsWith("|") && i + 1 < lines.size && tableSep.containsMatchIn(lines[i + 1].trim())) {
                    flush()
                    val rows = arrayListOf(cells(t))
                    i += 2
                    while (i < lines.size && lines[i].trim().startsWith("|")) { rows.add(cells(lines[i])); i++ }
                    blocks.add(MDBlock.Table(rows))
                } else if (t.startsWith(">")) {
                    flush()
                    val q = ArrayList<String>()
                    while (i < lines.size && lines[i].trim().startsWith(">")) { q.add(lines[i].trim().drop(1).trim()); i++ }
                    blocks.add(MDBlock.Quote(q.joinToString("\n")))
                } else if (bulletItem(t) != null) {
                    flush()
                    val items = ArrayList<String>()
                    while (i < lines.size) {
                        val lt = lines[i].trim()
                        val item = bulletItem(lt)
                        if (item != null) {
                            val indent = lines[i].takeWhile { it == ' ' }.length
                            items.add("    ".repeat(indent / 2) + item); i++
                        } else if (lt.isNotEmpty() && items.isNotEmpty() && lines[i].startsWith("  ")) {
                            items[items.size - 1] = items.last() + " " + lt; i++
                        } else break
                    }
                    blocks.add(MDBlock.Bullet(items))
                } else if (numbered.containsMatchIn(t)) {
                    flush()
                    val start = numbered.find(t)?.groupValues?.get(1)?.toIntOrNull() ?: 1
                    val items = ArrayList<String>()
                    while (i < lines.size) {
                        val m = numbered.find(lines[i].trim()) ?: break
                        items.add(lines[i].trim().substring(m.range.last + 1)); i++
                    }
                    blocks.add(MDBlock.Numbered(items, start))
                } else {
                    para.add(t); i++
                }
            }
        }
        flush()
        return blocks
    }

    private fun heading(t: String): MDBlock? {
        val hashes = t.takeWhile { it == '#' }.length
        if (hashes !in 1..6 || t.getOrNull(hashes) != ' ') return null
        return MDBlock.Heading(hashes, t.drop(hashes + 1))
    }

    private fun bulletItem(t: String): String? {
        for (p in listOf("- ", "* ", "+ ", "• ")) {
            if (t.startsWith(p)) {
                var s = t.drop(p.length)
                if (s.startsWith("[ ] ")) s = "☐ " + s.drop(4)
                else if (s.startsWith("[x] ") || s.startsWith("[X] ")) s = "☑ " + s.drop(4)
                return s
            }
        }
        return null
    }

    private fun cells(row: String): List<String> {
        var s = row.trim()
        if (s.startsWith("|")) s = s.drop(1)
        if (s.endsWith("|")) s = s.dropLast(1)
        return s.split("|").map { it.trim() }
    }
}

/** Inline markdown: **bold**, *italic* / _italic_, `code`, [links](url), bare https:// links. */
fun inlineMarkdown(s: String, codeBg: Color, linkColor: Color): AnnotatedString = buildAnnotatedString {
    var i = 0
    while (i < s.length) {
        val c = s[i]
        when {
            c == '`' -> {
                val end = s.indexOf('`', i + 1)
                if (end > i) {
                    withStyle(SpanStyle(fontFamily = FontFamily.Monospace, background = codeBg, fontSize = 14.sp)) { append(s.substring(i + 1, end)) }
                    i = end + 1
                } else { append(c); i++ }
            }
            s.startsWith("**", i) || s.startsWith("__", i) -> {
                val mark = s.substring(i, i + 2)
                val end = s.indexOf(mark, i + 2)
                if (end > i + 2) {
                    withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { append(inlineMarkdown(s.substring(i + 2, end), codeBg, linkColor)) }
                    i = end + 2
                } else { append(mark); i += 2 }
            }
            (c == '*' || c == '_') && i + 1 < s.length && s[i + 1] != ' ' && (i == 0 || !s[i - 1].isLetterOrDigit()) -> {
                val end = s.indexOf(c, i + 1)
                if (end > i + 1 && s[end - 1] != ' ') {
                    withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append(inlineMarkdown(s.substring(i + 1, end), codeBg, linkColor)) }
                    i = end + 1
                } else { append(c); i++ }
            }
            c == '[' -> {
                val close = s.indexOf("](", i)
                val endParen = if (close > 0) s.indexOf(')', close + 2) else -1
                if (close > i && endParen > close) {
                    val label = s.substring(i + 1, close)
                    val url = s.substring(close + 2, endParen)
                    withLink(LinkAnnotation.Url(url, TextLinkStyles(SpanStyle(color = linkColor, textDecoration = TextDecoration.Underline)))) {
                        append(label)
                    }
                    i = endParen + 1
                } else { append(c); i++ }
            }
            s.startsWith("https://", i) || s.startsWith("http://", i) -> {
                var end = i
                while (end < s.length && !s[end].isWhitespace() && s[end] != ')' && s[end] != ']') end++
                val url = s.substring(i, end).trimEnd('.', ',', ';', ':')
                withLink(LinkAnnotation.Url(url, TextLinkStyles(SpanStyle(color = linkColor, textDecoration = TextDecoration.Underline)))) { append(url) }
                i += url.length
            }
            else -> { append(c); i++ }
        }
    }
}

@Composable
fun MarkdownText(text: String, modifier: Modifier = Modifier) {
    val blocks = remember(text) { MarkdownParser.parse(text) }
    SelectionContainer(modifier) {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
            for (b in blocks) BlockView(b)
        }
    }
}

@Composable
private fun md(s: String) = inlineMarkdown(s, Theme.surfaceRaised, Theme.textPrimary)

@Composable
private fun BlockView(block: MDBlock) {
    when (block) {
        is MDBlock.Heading -> Text(md(block.text), color = Theme.textPrimary, fontWeight = if (block.level <= 2) FontWeight.Bold else FontWeight.SemiBold,
            fontSize = when (block.level) { 1 -> 22.sp; 2 -> 19.sp; else -> 17.sp }, modifier = Modifier.padding(top = 4.dp))
        is MDBlock.Paragraph -> Text(md(block.text), color = Theme.textPrimary, fontSize = 16.sp, lineHeight = 23.sp)
        is MDBlock.Bullet -> Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            for (item in block.items) {
                val depth = item.takeWhile { it == ' ' }.length / 4
                Row(Modifier.padding(start = (depth * 18).dp)) {
                    Text(if (depth > 0) "◦" else "•", color = Theme.textSecondary, fontSize = 16.sp)
                    Spacer(Modifier.width(10.dp))
                    Text(md(item.trim()), color = Theme.textPrimary, fontSize = 16.sp, lineHeight = 22.sp)
                }
            }
        }
        is MDBlock.Numbered -> Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            block.items.forEachIndexed { idx, item ->
                Row {
                    Text("${block.start + idx}.", color = Theme.textSecondary, fontSize = 16.sp)
                    Spacer(Modifier.width(8.dp))
                    Text(md(item), color = Theme.textPrimary, fontSize = 16.sp, lineHeight = 22.sp)
                }
            }
        }
        is MDBlock.Quote -> Row(Modifier.height(IntrinsicSize.Min)) {
            Spacer(Modifier.width(3.dp).fillMaxHeight().background(Theme.strokeStrong, RoundedCornerShape(2.dp)))
            Spacer(Modifier.width(12.dp))
            Text(md(block.text), color = Theme.textSecondary, fontStyle = FontStyle.Italic, fontSize = 16.sp)
        }
        is MDBlock.Code -> CodeBlock(block.lang, block.body)
        is MDBlock.Table -> TableBlock(block.rows)
        MDBlock.Rule -> Spacer(Modifier.fillMaxWidth().h(1.dp).background(Theme.stroke))
    }
}

@Composable
fun CodeBlock(language: String, code: String) {
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1500); copied = false } }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Theme.codeBackground).border(1.dp, Theme.stroke, RoundedCornerShape(14.dp))) {
        Row(Modifier.fillMaxWidth().background(Theme.surface).padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(language.ifEmpty { "code" }, color = Theme.textSecondary, fontSize = 12.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
            Text(if (copied) "Copied" else "Copy", color = Theme.textSecondary, fontSize = 12.sp,
                modifier = Modifier.clickable { copyToClipboard(code); Haptics.tap(); copied = true })
        }
        Row(Modifier.horizontalScroll(rememberScrollState())) {
            Text(code, color = Theme.textPrimary, fontFamily = FontFamily.Monospace, fontSize = 13.sp, modifier = Modifier.padding(14.dp))
        }
    }
}

@Composable
private fun TableBlock(rows: List<List<String>>) {
    Column(Modifier.clip(RoundedCornerShape(12.dp)).border(1.dp, Theme.stroke, RoundedCornerShape(12.dp)).horizontalScroll(rememberScrollState())) {
        val cols = rows.maxOfOrNull { it.size } ?: 0
        rows.forEachIndexed { r, row ->
            Row(Modifier.background(if (r == 0) Theme.surfaceRaised else if (r % 2 == 0) Theme.surface else Color.Transparent)) {
                for (c in 0 until cols) {
                    Text(md(row.getOrElse(c) { "" }), color = Theme.textPrimary, fontSize = 14.sp,
                        fontWeight = if (r == 0) FontWeight.SemiBold else FontWeight.Normal,
                        modifier = Modifier.widthIn(min = 80.dp, max = 260.dp).padding(horizontal = 12.dp, vertical = 8.dp))
                }
            }
        }
    }
}
