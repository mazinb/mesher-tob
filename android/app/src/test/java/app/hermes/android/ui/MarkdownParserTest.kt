package app.hermes.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test

class MarkdownParserTest {
    @Test fun headingsDoNotDuplicateOrSkipFollowingContent() {
        val blocks = MarkdownParser.parse("# Title\nFirst paragraph\n## Section\n- Fact one\n- Fact two")
        assertEquals(listOf(
            MDBlock.Heading(1, "Title"),
            MDBlock.Paragraph("First paragraph"),
            MDBlock.Heading(2, "Section"),
            MDBlock.Bullet(listOf("Fact one", "Fact two"))
        ), blocks)
    }

    @Test fun consecutiveHeadingsAndBlankLinesStaySeparate() {
        val blocks = MarkdownParser.parse("# Title\n## Subheading\n\nBody")
        assertEquals(listOf(MDBlock.Heading(1, "Title"), MDBlock.Heading(2, "Subheading"), MDBlock.Paragraph("Body")), blocks)
    }
}
