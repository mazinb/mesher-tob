package app.hermes.android.model

import org.junit.Assert.*
import org.junit.Test

class ArtifactTest {
    @Test fun separateArtifactOwners() {
        assertEquals("0e67af4ac16e747e809290964c448abb945593bbc29896ca4ed0a6206e8d74d1", ArtifactLogic.cacheKey("Bót", "thread/a"))
        assertNotEquals(ArtifactLogic.cacheKey("a", "bc"), ArtifactLogic.cacheKey("ab", "c"))
        assertNotEquals(ArtifactLogic.cacheKey("a", "b/c"), ArtifactLogic.cacheKey("a", "b_c"))
    }

    @Test fun replayDoesNotDuplicateVersions() {
        val tool = ToolActivity("id", "write_file", "", true,
            args = """{"path":"./sample.MD","content":"one"}""")
        val initial = ArtifactLogic.ingest(ArtifactState(), listOf(tool), "/work", 1.0, true).state
        val replay = ArtifactLogic.ingest(initial, listOf(tool), "/work", 2.0, true).state
        assertEquals("/work/sample.MD", replay.artifacts.single().path)
        assertEquals(1, replay.artifacts.single().versions.size)
        assertEquals(initial, replay)
    }

    @Test fun sandboxPrecedesScripts() {
        val doc = ArtifactLogic.sandboxed("<!doctype html><script>test()</script>")
        assertTrue(doc.indexOf("connect-src 'none'") in 0 until doc.indexOf("<script>"))
        assertTrue(doc.contains("form-action 'none'"))
        assertNull(ArtifactKind.of("sample.html.exe"))
    }
}
