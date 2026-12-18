package app.hermes.android.model

import org.junit.Assert.*
import org.junit.Test

class BrowserTest {
    private fun block(json: String) = "Review\n```phone-browser\n$json\n```"
    private val read = """{"action":"get_page"}"""

    @Test fun proposalsAreBoundedAndFinal() {
        val reply = block("""{"actions":[$read]}""")
        assertEquals(1, BrowserProtocol.actions(reply).size)
        assertTrue(BrowserProtocol.actions(reply + " trailing text").isEmpty())
        assertTrue(BrowserProtocol.actions(block("""{"action":"javascript"}""")).isEmpty())
        assertTrue(BrowserProtocol.actions(block(List(13) { read }.joinToString(",", "[", "]"))).isEmpty())
        assertEquals("hello", BrowserProtocol.strip("hello" + BrowserProtocol.NOTE))
    }

    @Test fun hiddenResultsStayOutOfHistory() {
        val input = app.hermes.android.core.parseJson("""{"role":"user","display_kind":"hidden","text":"private"}""")!!
        assertTrue(ChatMessage.fromTranscript(listOf(input)).isEmpty())
    }
}
