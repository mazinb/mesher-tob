package app.hermes.android.model

import org.junit.Assert.*
import org.junit.Test

class PlanTest {
    private val path = "/profile/plans/release.md"
    private val text = """
<!-- hermes-plan v1 -->
# Release
- plan: release
- state: active
## Steps
### S1 · Build
- status: running
- owner: subagent:builder
### S2 · Review
- status: needs-approval
- attempts: 2
### S3 · Check
- status: done
## Log
- started
""".trim()

    @Test fun progressAndOwnership() {
        val doc = PlanParser.parse(text)!!
        assertEquals(1, doc.runningCount)
        assertEquals(1, doc.doneCount)
        assertEquals(1, doc.waitingOnYou)
        assertEquals("Subagent · builder", doc.steps.first().ownerLabel)
    }

    @Test fun profileAndFormat() {
        assertTrue(PlanParser.compatible(text, path))
        assertFalse(PlanParser.compatible(text, "/profile/plans/other.md"))
        assertFalse(PlanParser.compatible(text.replace("active", "unknown"), path))
        assertNull(PlanParser.parse(text.replace("S2", "S1")))
        assertNull(PlanParser.parse("# Plain Markdown"))
        assertEquals(listOf(path), PlanParser.pinned("/other/plans/x.md\n/profile/plans/../x.md\n" + path, "/profile"))
    }

    @Test fun controls() {
        val paused = PlanParser.setState(text, PlanState.PAUSED)
        assertFalse(PlanParser.parse(paused)!!.isLive)
        assertNull(PlanParser.approve(paused, "S2"))
        val stopped = PlanParser.setState(paused, PlanState.STOPPED)
        assertEquals(PlanState.STOPPED, PlanParser.parse(stopped)!!.state)
        assertTrue(PlanParser.parse(PlanParser.setState(stopped, PlanState.ACTIVE))!!.isLive)
        assertNull(PlanParser.approve(text, "S1"))
        val approved = PlanParser.approve(text, "S2")!!
        assertEquals(PlanStepStatus.TODO, PlanParser.parse(approved)!!.steps[1].status)
        assertTrue(approved.contains("- attempts: 0") && approved.contains("- started"))
        assertNull(PlanParser.approve(approved, "S2"))
    }
}
