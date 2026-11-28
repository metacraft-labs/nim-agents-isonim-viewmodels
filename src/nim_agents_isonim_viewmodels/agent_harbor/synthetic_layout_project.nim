## One coherent invented project for the full-window layout stories: the
## repository `noir-space-ship` (a Noir program whose space ship's shield
## takes hits from asteroids), its four initiatives and twelve sessions, and
## the Agent Harbor data its panels read, in Agent Harbor's wire shapes and
## through the same readers and scripted sources as the other synthetic
## sets. Every session, branch, commit, host, test, duration, message and
## person in this module is invented; nothing here is captured data.
##
## It is a separate project from the relay change of `synthetic_changes.nim`,
## `synthetic_inbox.nim` and `synthetic_test_runs.nim`: those sets are not
## touched, and no story mixes the two projects. This module imports them
## only for their builders and platform constants.
##
## What it holds:
##
## - **The ids.** The four initiatives (`ShieldInitiative` …) and the twelve
##   sessions (`ClampSession` … `WorkspaceAnswerSession`), as the one
##   definition a front-end's own project data imports
##   (`ProjectInitiativeIds`, `ProjectSessionIds`).
## - **Two moments** (`LayoutProjectMoments`): `default-layout`, where the
##   clamp session ("Clamp the shield at zero after a hit") is at work, and
##   `task-details`, where the drained-field session waits on its question
##   as well. `waitingSessions` names the sessions that wait at each.
## - **Two timelines** (`layoutTimelineSource`): the clamp session's, still
##   running (it reproduces the failure, changes `src/shield.nr:34`, runs
##   `nargo test`, commits `4f2c9e1b` and re-runs `shield_never_negative`),
##   and the drained-field session's, which ends on its question. Each ends
##   with the session's own last words (`ClampLastWords`,
##   `DrainedQuestion`).
## - **The clamp branch's review record** (`ShieldPlan`, read by
##   `review_record.parseReviewRecord`): the shield initiative's milestones
##   with Spec Changes entries, Verification entries naming the six tests of
##   the catalog (so `test_runs.joinVerifications` joins every one),
##   Implementation Details and Key Source Files; the shield milestones'
##   verification counts derived from it (`shieldMilestoneCounts`), so the
##   initiative's progress and the Tests tab read one source; and its change
##   (`layoutChangesSource`): the committed diff of `4f2c9e1b`, whose one
##   hunk is the clamp in `calculate_damage`, and one uncommitted file.
## - **The inbox** (`layoutInboxSource`): one item per waiting session, in
##   the server's order (`GET /api/v1/inbox`, read by `inboxFromJson`), each
##   of the kind the session's wait implies and with its page.
## - **The test runs** (`layoutTestRunsSource`): the six tests' catalog on
##   `linux-x86_64`, `linux-arm64` and `macos-arm64`, and one finished run of
##   the clamp's change on all three in the proposed event shape
##   (`test_runs.applyTestRunEvent`). macOS reads `5 passed · 1 failed` in
##   33.8 s: `negative_field_fails` timed out there and was recorded
##   (`rec-negative-macos`). Each platform's served totals agree with its
##   cells (`PlatformTotals`).
## - **The executor summary and token usage** (`LayoutExecutors`,
##   `ClampTokenUsage`). The executor summary is in the shape of Agent
##   Harbor's `GET /api/v1/executors/summary` (`total`, `available`, `byOs`).
##   Token usage is not served as a value: the WebUI adds up the
##   `input_tokens` and `output_tokens` of a session's `turn_complete`
##   events against the model's context window. `TokenUsageSnapshot` holds
##   that sum in the WebUI's snapshot shape; it is a PROPOSED shape, read by
##   nothing here yet.
##
## Every session's state, title, agent, host and branch is the one the
## layout stories' working set gives it; `tests/test_synthetic_layout_project.nim`
## checks the invariants that hold the parts together.
##
## Plain data: identical on the C and JS targets.

import std/[json, strutils]
import nim_agents/agent_harbor/test_runs
import ./data_source
import ./scripted_actions
import ./session_events
import ./synthetic_changes
import ./synthetic_test_runs

export data_source, scripted_actions

const
  ProjectRepository* = "noir-space-ship"
    ## The invented repository every part of this project is about.

  ShieldInitiative* = "shield-hardening"
  FixturesInitiative* = "asteroid-fixtures"
  RunnersInitiative* = "remote-runners"
  ReleaseInitiative* = "release-0-4"
  ProjectInitiativeIds* = [ShieldInitiative, FixturesInitiative,
                           RunnersInitiative, ReleaseInitiative]
    ## The project's initiatives, in the order the stories list them.

  ClampSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a01"
    ## "Clamp the shield at zero after a hit": the change under review.
  DrainedTestSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a02"
    ## "Add a test for an asteroid field that drains the shield".
  RegenCapSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a03"
  OverflowSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a04"
    ## "Make calculate_damage safe for masses above u32": waits on a question.
  StatusReportSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a05"
  FixtureLoaderSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a06"
  SeededFieldSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a07"
  RemoteRunSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a08"
  UploadSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a09"
  MacTimeoutSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a10"
    ## "Fix the negative-field test that times out on macOS": waits on a
    ## question.
  ChangelogSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a11"
    ## "Write the 0.4 changelog": its turn ended, over to the operator.
  WorkspaceAnswerSession* = "5c1a3e70-7b2d-4c11-9a0e-3f6d2b8c1a12"
  ProjectSessionIds* = [ClampSession, DrainedTestSession, RegenCapSession,
                        OverflowSession, StatusReportSession,
                        FixtureLoaderSession, SeededFieldSession,
                        RemoteRunSession, UploadSession, MacTimeoutSession,
                        ChangelogSession, WorkspaceAnswerSession]
    ## The project's sessions, in the order the stories list them.

  LayoutProjectMoments* = ["default-layout", "task-details"]
    ## The moments this module's data describes.
  ProjectNowMs* = 1_793_889_000_000'i64
    ## The moments' clock: 2026-11-05 14:30 UTC.

  ClampBranch* = "fix/clamp-shield-at-zero"
  ClampCommit* = "4f2c9e1b"
    ## "fix(shield): clamp the shield at zero after a hit".
  ShieldPath* = "src/shield.nr"
  TestsPath* = "src/tests.nr"
  ShieldPlanPath* = "milestones/" & ShieldInitiative & ".milestones.org"
  NargoRunner* = "nargo"

  # Each session's own last words, as its fleet row's activity line says them.
  ClampLastWords* = "Clamped the damage to remaining_shield at src/shield.nr:34; " &
    "re-running shield_never_negative."
  DrainedQuestion* = "Should drained_field_fails expect the shield at exactly 0 " &
    "after pass 5, or anything below 1?"
  OverflowQuestion* = "Cast the masses to u64 before multiplying, or keep Field " &
    "arithmetic and range-check the product?"
  MacTimeoutQuestion* = "negative_field_fails takes 41 s on macos-arm64 against " &
    "6 s on Linux; raise its timeout, or split the field into two tests?"
  ChangelogLastWords* = "The 0.4 changelog lists the clamp, the regeneration cap " &
    "and the fixture loader; over to you for the wording."

const
  ClampHunk* = """@@ -31,5 +31,8 @@ fn calculate_damage(initial_shield: Field, remaining_shield: Field, mass: Field) -> Field {
     else{
         damage = mass * (100 - shield_pct);
     }
-    damage
+    if(damage as u32 > remaining_shield as u32){
+        damage = remaining_shield;
+        }
+    damage as Field
 }
"""
    ## The change: the bare `damage` `calculate_damage` returned became the
    ## clamp. The lines are the story program's own `src/shield.nr`.

# ---------------------------------------------------------------------------
# Who waits
# ---------------------------------------------------------------------------

proc checkMoment(moment: string) =
  if moment notin LayoutProjectMoments:
    raise newException(ValueError, "no layout project moment named " & moment)

proc waitingSessions*(moment: string): seq[string] =
  ## The sessions waiting for the operator at `moment`, in the inbox's
  ## order: two questions and an ended turn, and at `task-details` the
  ## drained-field question first. Raises `ValueError` for an unknown moment.
  checkMoment(moment)
  if moment == "task-details": result.add DrainedTestSession
  result.add [MacTimeoutSession, OverflowSession, ChangelogSession]

# ---------------------------------------------------------------------------
# Timelines
# ---------------------------------------------------------------------------

type
  Events = object
    seconds: int
    list: seq[JsonNode]

proc add(e: var Events; body: JsonNode; after = 20) =
  ## `body`, `after` seconds after the event before it.
  e.seconds += after
  var event = body.copy
  event["timestamp"] = %(int64(e.seconds) * 1_000_000)
  e.list.add event

proc command(e: var Events; id, cmd: string; exitCode: int; output: string;
             seconds: int) =
  ## A command that ran for `seconds`.
  e.add commandCall(id, cmd)
  e.add(toolResult(id, "runCmd", exitCode, output), after = seconds)

proc lastAt(e: var Events; minute: int; body: JsonNode) =
  ## `body` as the session's last event, `minute` minutes after its start.
  e.add(body, after = max(1, minute * 60 - e.seconds))

proc clampTimeline(): seq[JsonNode] =
  ## The clamp session at `default-layout`: started 38 minutes ago, its last
  ## event a minute ago, `nargo test shield_never_negative` running.
  var e: Events
  e.add(statusEvent("running"), after = 0)
  e.add userInput("shield_never_negative fails on the negative field. Find where " &
    "the shield goes below zero and fix it; I'm stepping through the recording too.")
  e.command("c1", "nargo test shield_never_negative", 1,
    "[noir_space_ship] Testing shield_never_negative... FAIL\n" &
    "error: Failed assertion: \"the shield never goes below zero\"\n" &
    "   src/tests.nr:9:5", 48)
  e.command("c2", "ct record-test shield_never_negative", 0,
    "Recorded shield_never_negative as rec-shield-never-negative", 61)
  e.add fileRead(ShieldPath)
  e.add(thoughtEvent("Pass 2 of iterate_asteroids hits for 2000 with 9000 left, " &
    "and calculate_damage returns the raw damage, so a later hit can take more " &
    "than is left."), after = 1000)
  e.add(diffEvent(ShieldPath, 4, 1, ClampHunk), after = 300)
  e.command("c3", "nargo test", 0, "[noir_space_ship] 6 tests passed", 540)
  e.command("c4", "git commit -am \"fix(shield): clamp the shield at zero after a hit\"",
    0, "[" & ClampBranch & " " & ClampCommit &
    "] fix(shield): clamp the shield at zero after a hit\n 1 file changed, 4 insertions(+), 1 deletion(-)",
    2)
  e.add(fileEdit("README.md", 2, 0, "Say that a hit never takes the shield below zero."),
        after = 120)
  e.add commandCall("c5", "nargo test shield_never_negative")
  e.lastAt(37, agentReply(ClampLastWords))
  e.list

proc drainedTimeline(): seq[JsonNode] =
  ## The drained-field session at `task-details`: started 61 minutes ago,
  ## its question two minutes ago.
  var e: Events
  e.add(statusEvent("running"), after = 0)
  e.add userInput("Add a test with an asteroid field heavy enough to drain the " &
    "shield, so the clamp has something to fail on.")
  e.add fileRead(TestsPath)
  e.add fileRead(ShieldPath)
  e.add(fileEdit(TestsPath, 11, 0, "Add drained_field_fails over a heavier field."),
        after = 1200)
  e.command("d1", "nargo test drained_field_fails", 0,
    "[noir_space_ship] Testing drained_field_fails... ok", 52)
  e.add(thoughtEvent("The field leaves 1200 of the shield: too light to drain it."))
  e.add(fileEdit(TestsPath, 1, 1, "Raise the masses to " &
    "[2000, 3000, 6000, 1600, 1290, 1110, 1, 1]."), after = 1980)
  e.command("d2", "nargo test drained_field_fails", 1,
    "[noir_space_ship] Testing drained_field_fails... FAIL\n" &
    "error: Failed assertion: \"the shield never goes below zero\"", 52)
  e.command("d3", "ct record-test drained_field_fails", 0,
    "Recorded drained_field_fails as rec-drained-field", 70)
  e.add(agentReply("Wrote drained_field_fails with masses [2000, 3000, 6000, 1600, " &
    "1290, 1110, 1, 1]; the shield reaches 0 at pass 5, and the test fails before " &
    "the clamp, as it should."), after = 10)
  e.lastAt(59, agentQuestion(DrainedQuestion, ["Exactly 0", "Anything below 1"]))
  e.list

proc layoutTimeline*(sessionId: string): seq[JsonNode] =
  ## The invented events of `sessionId`, oldest first, stamped in µs since
  ## the session started: the clamp session's at `default-layout`, the
  ## drained-field session's at `task-details`. Raises `ValueError` for any
  ## other session.
  case sessionId
  of ClampSession: clampTimeline()
  of DrainedTestSession: drainedTimeline()
  else: raise newException(ValueError, "no invented timeline for session " & sessionId)

proc layoutTimelineSource*(): TimelineDataSource =
  ## A source serving both timelines.
  newTimelineDataSource(@[(ClampSession, layoutTimeline(ClampSession)),
                          (DrainedTestSession, layoutTimeline(DrainedTestSession))],
                        label = "invented project: " & ProjectRepository)

# ---------------------------------------------------------------------------
# The clamp branch's review record and change
# ---------------------------------------------------------------------------

const
  ShieldPlan* = """
#+TITLE: Shield model hardening Milestones

* Milestones

** SH-M0: Specification
   :PROPERTIES:
   :status: completed
   :END:

*** Spec Changes
    - spec: specs/Shield-Model.md
      sections: SHIELD-REQ1 The shield never goes below zero; SHIELD-REQ2 Regeneration stops at capacity
      summary: A hit takes at most the shield that is left, and regeneration never exceeds the initial shield.
      commits: 2b7d4e19
      approval: approved 2026-11-03 by Dana Reyes (feedback fb-shield-1)
    - spec: specs/Glossary.md
      summary: Define remaining shield and regeneration.
      commits: 2b7d4e19
      approval: editorial

*** Verification
    - test_name: positive_field_survives
      file: src/tests.nr
      description: The ship survives the positive asteroid field.
      status: passing
    - test_name: negative_field_fails
      file: src/tests.nr
      description: The ship does not survive the negative asteroid field.
      status: passing 2026-11-04 at 9b81d02

** SH-M1: Clamp at zero
   :PROPERTIES:
   :status: in_progress
   :END:

*** Verification
    - test_name: shield_never_negative
      file: src/tests.nr
      description: No hit takes the shield below zero, on either field.
      status: passing 2026-11-05 at 4f2c9e1b
    - test_name: drained_field_fails
      file: src/tests.nr
      description: A field heavy enough to drain the shield leaves it at zero, not below.
      status: pending

*** Implementation Details
    calculate_damage clamps the damage it returns:
    - =calculate_damage= returns the damage, or the remaining shield when the damage is larger.
    - =iterate_asteroids= is unchanged; it subtracts what calculate_damage returns.

    Regeneration after a hit that drains the shield is the cap's milestone, SH-M2.

*** Key Source Files
    - =src/shield.nr= — the damage, regeneration and status report.
    - =src/tests.nr= — the crate's tests.

** SH-M2: Regeneration cap
   :PROPERTIES:
   :status: in_progress
   :END:

*** Verification
    - test_name: regeneration_never_exceeds_capacity
      file: src/tests.nr
      description: A pass that starts at 9500 regenerates to 10000, not beyond.
      status: pending

** SH-M3: Damage overflow
   :PROPERTIES:
   :status: blocked
   :END:

*** Spec Changes
    - spec: specs/Shield-Model.md
      sections: SHIELD-REQ4 Damage never wraps
      summary: A heavy asteroid's damage is computed without wrapping, whatever its mass.
      commits: 6e0c3a58
      approval: pending

** SH-M4: Per-hit status report
   :PROPERTIES:
   :status: completed
   :END:

*** Spec Changes
    - spec: specs/Status-Report.md
      summary: Print the shield percentage after every hit.
      commits: 8a91f2c4
      approval: approved 2026-11-04 by Dana Reyes (feedback fb-shield-2)

*** Verification
    - test_name: status_report_prints_percentage
      file: src/tests.nr
      description: Every pass prints the shield as a percentage and in points.
      status: passing
"""
    ## The shield initiative's plan, with its review record.

  ClampCommitted* = "diff --git a/src/shield.nr b/src/shield.nr\n" &
    "index 7c5e0a3..d41b9f6 100644\n--- a/src/shield.nr\n+++ b/src/shield.nr\n" &
    ClampHunk
    ## The committed diff of `4f2c9e1b`.

  ClampUncommitted* = """diff --git a/README.md b/README.md
index 3e8a2f1..5b0d7c9 100644
--- a/README.md
+++ b/README.md
@@ -4,2 +4,4 @@
 The shield takes a hit from each asteroid and regenerates a tenth of its capacity.
 The ship survives a field when any shield is left after the last asteroid.
+
+A hit never takes the shield below zero: the damage is clamped to the shield that is left.
"""
    ## The session's one uncommitted file.

proc shieldRecord*(text = ShieldPlan): ReviewRecord =
  ## `text` (the shield plan by default) read as the review record the
  ## Changes and Tests panels show; pass `text` to read an edited plan.
  parseReviewRecord(ShieldPlanPath, text)

type
  MilestoneVerifications* = object
    ## One milestone of the shield plan and its verification counts.
    milestoneId*: string
    counts*: VerificationCounts

proc verificationCounts*(milestone: ReviewMilestone): VerificationCounts =
  ## `milestone`'s Verification entries counted by status, as the Changes
  ## panel's Tests tab reads each one (`verificationStatusOf`'s leading
  ## token, so `passing 2026-11-05 at 4f2c9e1b` is passing). An entry whose
  ## status is not one of the three is counted pending: it is not verified,
  ## and it is still counted, so the counts add up to the entries.
  for v in milestone.verifications:
    case v.status
    of vsPassing: inc result.passing
    of vsFailing: inc result.failing
    of vsPending, vsUnknown: inc result.pending

proc shieldMilestoneCounts*(text = ShieldPlan): seq[MilestoneVerifications] =
  ## Every milestone of the shield plan (`text`, the plan by default), in
  ## plan order, with its verification counts (`verificationCounts`). The
  ## Initiative Progress panel's per-milestone tests line takes these, so it
  ## and the Changes panel's Tests tab show one number from one source. A
  ## milestone with no Verification entry has none of the three (`no
  ## tests`). The counts are the plan's own statuses; the test run of the
  ## clamp change is a different record and does not change them.
  for m in shieldRecord(text).milestones:
    result.add MilestoneVerifications(milestoneId: m.id, counts: verificationCounts(m))

proc clampChange*(): ChangeDiff =
  ## The clamp branch against its merge base: the committed diff and the
  ## uncommitted one, joined.
  mergeBaseRelative(parseUnifiedDiff(ClampCommitted),
                    parseUnifiedDiff(ClampUncommitted, coUncommitted))

proc layoutChangesScope*(): ReviewScope =
  ## The clamp change: the shield initiative's plan and the clamp session.
  ReviewScope(taskId: ShieldInitiative, sessionId: ClampSession)

proc layoutChangesSource*(): ScriptedActionSource =
  ## The clamp change's review record and its change, against the merge base
  ## and as the session's own changes.
  result = newScriptedActionSource("invented project: " & ProjectRepository &
                                   ", the clamp change")
  result.reviews.add (ShieldInitiative, TaskReview(record: shieldRecord(), hasPlan: true))
  let bases = @[SinceMain, SessionChanges]
  result.addDiff(ClampSession, SinceMain, clampChange(), bases)
  result.addDiff(ClampSession, SessionChanges,
                 parseUnifiedDiff(ClampUncommitted, coUncommitted), bases)

# ---------------------------------------------------------------------------
# The inbox
# ---------------------------------------------------------------------------

proc iso(ms: int64): string =
  ## `ms` (on 2026-11-05, UTC) as ISO-8601.
  let dayStart = ProjectNowMs - (14 * 3600 + 30 * 60) * 1000
  let total = int((ms - dayStart) div 1000)
  proc two(x: int): string = (if x < 10: "0" else: "") & $x
  doAssert total >= 0 and total < 86400, "an invented moment outside 2026-11-05"
  "2026-11-05T" & two(total div 3600) & ":" & two((total mod 3600) div 60) & ":" &
    two(total mod 60) & "Z"

proc minutesAgo(minutes: int): string = iso(ProjectNowMs - int64(minutes) * 60_000)

proc inboxSession(id, title, agent, host: string): JsonNode =
  %*{"id": id, "title": title, "host": host, "agent": agent, "status": "running",
     "label": title}

proc itemId*(sessionId: string): string =
  ## The id of the inbox item of `sessionId`.
  case sessionId
  of DrainedTestSession: "inbox-drained-field"
  of MacTimeoutSession: "inbox-macos-timeout"
  of OverflowSession: "inbox-damage-overflow"
  of ChangelogSession: "inbox-changelog"
  else: raise newException(ValueError, "no inbox item for session " & sessionId)

proc itemOf(sessionId: string): JsonNode =
  ## The served item of a waiting session.
  case sessionId
  of DrainedTestSession:
    %*{"id": itemId(sessionId), "kind": "blocked_question",
       "session": inboxSession(sessionId,
         "Add a test for an asteroid field that drains the shield", "Codex", "ws-ada"),
       "priority": "normal", "effectivePriority": "high",
       "explanation": "Raised: its model cache is warm for three more minutes.",
       "enteredAt": minutesAgo(2),
       "cacheWarmth": {"state": "warm", "deadline": iso(ProjectNowMs + 180_000),
                       "confidence": "estimated"},
       "boost": {"reason": "cache_warm", "reasons": ["cache_warm", "recent"],
                 "deadline": iso(ProjectNowMs + 180_000)},
       "question": DrainedQuestion}
  of MacTimeoutSession:
    %*{"id": itemId(sessionId), "kind": "blocked_question",
       "session": inboxSession(sessionId,
         "Fix the negative-field test that times out on macOS", "Grok", "mac-arm64-2"),
       "priority": "high", "effectivePriority": "high",
       "explanation": "High: the macOS runs of the shield work wait on it.",
       "enteredAt": minutesAgo(9),
       "cacheWarmth": {"state": "expiring", "confidence": "exact"},
       "question": MacTimeoutQuestion}
  of OverflowSession:
    %*{"id": itemId(sessionId), "kind": "blocked_question",
       "session": inboxSession(sessionId,
         "Make calculate_damage safe for masses above u32", "Grok", "linux-x64-4"),
       "priority": "normal", "effectivePriority": "normal",
       "explanation": "Waiting longest of the normal items.",
       "enteredAt": minutesAgo(12),
       "cacheWarmth": {"state": "cold"},
       "question": OverflowQuestion}
  of ChangelogSession:
    %*{"id": itemId(sessionId), "kind": "ended_turn",
       "session": inboxSession(sessionId, "Write the 0.4 changelog", "Opencode",
                               "linux-x64-4"),
       "priority": "low", "effectivePriority": "low",
       "explanation": "Low priority; the release waits on the shield work.",
       "enteredAt": minutesAgo(31),
       "cacheWarmth": {"state": "neutral"}}
  else: raise newException(ValueError, "session " & sessionId & " does not wait")

proc detailOf(sessionId: string): InboxItemDetail =
  ## The page of a waiting session's item.
  let node = case sessionId
    of DrainedTestSession:
      %*{"itemId": itemId(sessionId), "sessionId": sessionId,
         "kind": "blocked_question", "blocked": true, "requestId": "q-drained-1",
         "prompt": DrainedQuestion, "form": "single_choice", "familiar": true,
         "options": [{"id": "exactly-zero", "label": "Exactly 0"},
                     {"id": "below-one", "label": "Anything below 1"}]}
    of MacTimeoutSession:
      %*{"itemId": itemId(sessionId), "sessionId": sessionId,
         "kind": "blocked_question", "blocked": true, "requestId": "q-macos-1",
         "prompt": MacTimeoutQuestion, "form": "single_choice", "familiar": true,
         "options": [{"id": "raise-timeout", "label": "Raise its timeout to 60 s"},
                     {"id": "split-field", "label": "Split the field into two tests"}]}
    of OverflowSession:
      %*{"itemId": itemId(sessionId), "sessionId": sessionId,
         "kind": "blocked_question", "blocked": true, "requestId": "q-overflow-1",
         "prompt": OverflowQuestion, "form": "single_choice", "familiar": true,
         "options": [{"id": "u64", "label": "Cast to u64"},
                     {"id": "field", "label": "Keep Field and range-check"}]}
    of ChangelogSession:
      %*{"itemId": itemId(sessionId), "sessionId": sessionId, "kind": "ended_turn",
         "lastReply": ChangelogLastWords, "familiar": true}
    else: raise newException(ValueError, "session " & sessionId & " does not wait")
  inboxItemDetailFromJson(node)

proc layoutInbox*(moment: string): InboxSnapshot =
  ## The operator's inbox at `moment`: one item per waiting session, in the
  ## server's order. Raises `ValueError` for an unknown moment.
  var items = newJArray()
  for i, sessionId in waitingSessions(moment):
    var item = itemOf(sessionId)
    item["position"] = %(i + 1)
    items.add item
  inboxFromJson(%*{"items": items, "generatedAt": iso(ProjectNowMs),
                   "nextChangeAt": iso(ProjectNowMs + 180_000)})

proc layoutInboxDetails*(moment: string): seq[InboxItemDetail] =
  ## The page of every item of `layoutInbox(moment)`, in its order.
  for sessionId in waitingSessions(moment): result.add detailOf(sessionId)

proc layoutInboxSource*(moment: string): ScriptedActionSource =
  ## The inbox at `moment` and its pages.
  result = newScriptedActionSource("invented project: " & ProjectRepository &
                                   ", the inbox at " & moment)
  result.inbox = layoutInbox(moment)
  result.details = layoutInboxDetails(moment)

# ---------------------------------------------------------------------------
# The test runs
# ---------------------------------------------------------------------------

type
  ProjectTest* = object
    ## One of the crate's tests, as the catalog lists it.
    name*: string
    line*: int

const
  ProjectTests* = [
    ProjectTest(name: "shield_never_negative", line: 4),
    ProjectTest(name: "drained_field_fails", line: 15),
    ProjectTest(name: "regeneration_never_exceeds_capacity", line: 27),
    ProjectTest(name: "positive_field_survives", line: 38),
    ProjectTest(name: "negative_field_fails", line: 46),
    ProjectTest(name: "status_report_prints_percentage", line: 55)]
    ## The six tests, in the catalog's order, all in `src/tests.nr`.
  LayoutPlatforms* = [LinuxX86, LinuxArm, MacArm]
    ## `linux-x86_64`, `linux-arm64` and `macos-arm64`, in the run's order.
  LayoutBackends* = ["reprobuild", "ah-executors", "ah-executors"]
    ## The backend that serves each of `LayoutPlatforms`.
  LayoutRunId* = "run-noir-space-ship-1"
  FailingTest* = "negative_field_fails"
  FailingRecording* = "rec-negative-macos"
    ## The recording of `negative_field_fails` on macOS, the one the stories
    ## open.
  NoirRecorder* = "ct-noir"
  MacTimeoutMessage* = "timed out after 30 s"

proc projectTestId*(name: string): string =
  ## The catalog id of the test named `name`.
  NargoRunner & "/" & TestsPath & "::" & name

proc projectCatalogTests*(): seq[CatalogTest] =
  ## The six tests as one platform's catalog lists them, ids in
  ## `projectTestId`'s form.
  for t in ProjectTests:
    result.add CatalogTest(id: projectTestId(t.name), runner: NargoRunner,
                           name: t.name, file: TestsPath, line: t.line)

proc layoutOffers*(): seq[PlatformOffer] =
  ## The three platforms, each with one backend whose `nargo` records.
  for i, p in LayoutPlatforms:
    result.add PlatformOffer(platform: testPlatform(p), backends: @[
      BackendOffer(backend: LayoutBackends[i], runners: @[
        RunnerAbility(runner: NargoRunner, canRecord: true,
                      recorders: @[NoirRecorder])])])

proc layoutCatalogs*(): seq[PlatformCatalog] =
  ## Each of `LayoutPlatforms` discovering the same six tests.
  for p in LayoutPlatforms:
    result.add catalogFor(p, projectCatalogTests())

proc durationMs(platform: int; test: int): int =
  ## How long each test took on each platform. macOS adds up to 33.8 s, as
  ## its run reads in the stories; `negative_field_fails` takes about 6 s on
  ## Linux and hits the 30 s timeout on macOS.
  const
    OnLinuxX86 = [120, 165, 210, 255, 5_900, 345]
    OnLinuxArm = [210, 270, 330, 390, 6_100, 510]
    OnMacArm = [380, 550, 720, 890, 30_000, 1_230]
  case platform
  of 0: OnLinuxX86[test]
  of 1: OnLinuxArm[test]
  else: OnMacArm[test]

proc platformRunEvents(platform: int): seq[TestRunEvent] =
  ## One platform's events: every test passes but `negative_field_fails` on
  ## macOS, which times out and is recorded (the run records failing tests).
  let features = LayoutPlatforms[platform]
  let id = LayoutRunId
  result.add runStartedEvent(id, features, LayoutBackends[platform], NargoRunner)
  var totals: TestCounts
  for i, t in ProjectTests:
    let testId = projectTestId(t.name)
    result.add testStartedEvent(id, features, testId)
    if platform == 2 and t.name == FailingTest:
      result.add outputEvent(id, features, testId, "stderr",
        FailingTest & " " & MacTimeoutMessage & " on macos-arm64 (6.1 s on linux-arm64): " &
        "compiling the circuit took 27 s")
      result.add failureEvent(id, features, testId, MacTimeoutMessage, TestsPath, t.line)
      result.add testFinishedEvent(id, features, testId, "failed", durationMs(platform, i))
      result.add traceStartedEvent(id, features, testId, NoirRecorder)
      result.add traceCreatedEvent(id, features, testId, FailingRecording)
      inc totals.failed
    else:
      result.add testFinishedEvent(id, features, testId, "passed", durationMs(platform, i))
      inc totals.passed
  var finished = runFinishedEvent(id, features)
  finished.totals = totals
  finished.hasTotals = true
  result.add finished

proc layoutTestRun*(): TestRunState =
  ## The clamp change's finished run on the three platforms.
  var platforms: seq[seq[string]]
  for p in LayoutPlatforms: platforms.add p
  result = newTestRunState(LayoutRunId, platforms, @LayoutBackends,
                           projectCatalogTests(), rmFailing, rpCertified,
                           startedMs = ProjectNowMs - 26 * 60_000)
  for p in 0 ..< LayoutPlatforms.len:
    result.foldEvents(platformRunEvents(p))

proc layoutTestRunsScope*(): ReviewScope =
  ## The clamp change: its plan (for the Verification join) and its session.
  layoutChangesScope()

proc layoutTestRunsSource*(): ScriptedTestRunSource =
  ## The three platforms, their catalogs, the shield plan and the finished
  ## run of the clamp session's change.
  result = newScriptedTestRunSource("invented project: " & ProjectRepository &
                                    ", the clamp change's tests")
  result.sessionId = ClampSession
  result.offers = layoutOffers()
  result.catalogs = layoutCatalogs()
  result.reviews.add (ShieldInitiative, TaskReview(record: shieldRecord(), hasPlan: true))
  result.runs = @[layoutTestRun()]

# ---------------------------------------------------------------------------
# Executors and token usage
# ---------------------------------------------------------------------------

type
  OsExecutorCount* = object
    os*: string              ## `linux`, `macos`, `windows`
    total*, available*: int

  ExecutorSummary* = object
    ## `GET /api/v1/executors/summary`: the fleet's executors and how many
    ## can take a task now, in all and per operating system (`byOs`).
    total*, available*: int
    byOs*: seq[OsExecutorCount]

  TokenUsageSnapshot* = object
    ## PROPOSED: one session's token usage, as the WebUI's status bar reads
    ## it -- the `input_tokens` and `output_tokens` of its `turn_complete`
    ## events, summed, against the model's context window (`maxTokens`).
    ## Agent Harbor serves the per-turn counts, not this sum.
    sessionId*: string
    totalInputTokens*, totalOutputTokens*: int
    maxTokens*: int
    turns*: int

const
  LayoutExecutors* = ExecutorSummary(total: 5, available: 3, byOs: @[
    OsExecutorCount(os: "linux", total: 3, available: 2),
    OsExecutorCount(os: "macos", total: 2, available: 1)])
    ## `3/5 executors`: two of the three Linux executors and one of the two
    ## macOS executors are free.
  ClampTokenUsage* = TokenUsageSnapshot(sessionId: ClampSession,
    totalInputTokens: 61_400, totalOutputTokens: 9_800, maxTokens: 200_000,
    turns: 7)
    ## The clamp session's usage: 71,200 of 200,000 tokens.

proc executorSummaryJson*(summary = LayoutExecutors): JsonNode =
  ## `summary` in its served shape.
  var byOs = newJObject()
  for c in summary.byOs:
    byOs[c.os] = %*{"total": c.total, "available": c.available}
  %*{"total": summary.total, "available": summary.available, "byOs": byOs}

proc osOfPlatform*(features: openArray[string]): string =
  ## The executor summary's OS key of a test platform (`os.macos` → `macos`),
  ## or "" when `features` names no OS.
  for f in features:
    if f.startsWith("os."): return f[3 .. ^1]
