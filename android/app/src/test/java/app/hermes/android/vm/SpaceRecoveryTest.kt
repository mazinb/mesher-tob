package app.hermes.android.vm

import app.hermes.android.model.ChatMessage
import app.hermes.android.model.Role
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.*
import org.junit.Test

class SpaceRecoveryTest {
    private val space = PulseSpace(name = "AI News", interests = "AI")
    private fun row(role: String, content: String) = JsonObject(mapOf("role" to JsonPrimitive(role), "content" to JsonPrimitive(content)))

    @Test fun recoversPromptBeyondLatestPage() = runBlocking {
        val older = listOf(row("user", space.oneTimePrompt(true))) + List(10) { row("tool", "result") }
        val latest = List(39) { row("tool", "result") } + row("assistant", "Final [source](https://example.com)")
        assertNull(spaceGenerationAnswer(space, ChatMessage.fromTranscript(latest)))
        val cursors = mutableListOf<String?>()
        val raw = collectSpaceTranscript { before ->
            cursors.add(before)
            if (before == null) latest to "older" else older to null
        }
        assertEquals(listOf(null, "older"), cursors)
        assertEquals("Final [source](https://example.com)", spaceGenerationAnswer(space, ChatMessage.fromTranscript(raw!!)))
    }

    @Test fun rejectsAmbiguousOrIncompleteReplies() {
        val user = ChatMessage(role = Role.USER, text = space.oneTimePrompt(true))
        val answer = ChatMessage(role = Role.ASSISTANT, text = "Done")
        assertEquals("Done", spaceGenerationAnswer(space, listOf(user, answer)))
        assertNull(spaceGenerationAnswer(space, listOf(user, user, answer)))
        assertNull(spaceGenerationAnswer(space, listOf(user.copy(text = "unrelated"), answer)))
        assertNull(spaceGenerationAnswer(space, listOf(user, answer.copy(isStreaming = true))))
        assertNull(spaceGenerationAnswer(space, listOf(user, answer.copy(errorText = "error"))))
        assertNull(spaceGenerationAnswer(space, listOf(user, answer.copy(text = ""))))
        assertNull(spaceGenerationAnswer(space, listOf(user, answer, user)))
    }

    @Test fun rejectsCyclesAndExcessPages() = runBlocking {
        var calls = 0
        assertNull(collectSpaceTranscript { calls++; listOf(1) to "same" })
        assertEquals(2, calls)
        calls = 0
        assertNull(collectSpaceTranscript { calls++; listOf(1) to calls.toString() })
        assertEquals(20, calls)
    }
    @Test fun waitsForFinishedSnapshot() {
        fun snap(vararg pairs: Pair<String, JsonPrimitive>) = JsonObject(mapOf(*pairs))
        assertFalse(spaceSnapshotReady(snap()))
        assertFalse(spaceSnapshotReady(snap("running" to JsonPrimitive(true))))
        assertTrue(spaceSnapshotReady(snap("running" to JsonPrimitive(false))))
        assertFalse(spaceSnapshotReady(snap("running" to JsonPrimitive(false), "status" to JsonPrimitive("failed"))))
        assertFalse(spaceSnapshotReady(snap("status" to JsonPrimitive("starting"))))
        assertTrue(spaceSnapshotReady(snap("status" to JsonPrimitive("idle"))))
    }
}
