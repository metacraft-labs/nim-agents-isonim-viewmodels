## The Changes viewmodel (`ChangesVM`): the four tabs in the reviewer's order
## and the tab it opens on (the milestone's "tab order"), the reader's state
## across restarts, the Spec Changes tiers and approval states, the Tests,
## Implementation Details and Code tabs, a task with no plan, the load
## states, a live source's answers (a plan it cannot serve, the session's
## branch beside its diff, a failed or unknown diff), and the writes that
## go through the scripted action seam.
##
## Test doubles, and why each is justified:
##
## - `ScriptedActionSource` (through `changesFixture`) is the prototypes'
##   production source for a change: the review-record and base-relative
##   diff reads are not served yet and the prototypes may not write to a
##   server, so every story reads and writes through it. Its record is what
##   the write tests read.
## - The package's stand-in source (`stand_in_sources.nim`), standing in
##   front of that scripted source, for what it cannot stage:
##   - with no way to send an action (`noActions`): a source that must
##     never show one as sent;
##   - with no way to read a file whole (`noFileContents`): the scripted
##     source serves its spec files whole, so only the seam's base answer
##     shows a source that cannot, whose cards must still be drawn;
##   - failing the session's test-runs read while the platforms and the
##     catalogs answer (`standInTab`): the scripted source's
##     `testRunsError` fails every test-run read at once and its
##     `catalogErrors` fail only catalogs, so it cannot fail the runs alone;
##   - holding the catalogs' reads until the test answers them: the scripted
##     source answers at once, so it cannot show the catalogs still loading;
##   - holding its file reads, its whole-file reads (`slFileContent`) and
##     its record and diff reads while each is in `holding` (`heldChanges`),
##     and failing them while each is in `failing`, each held read answered
##     when the test says with the scripted source's answer at that time: a
##     server whose reads answer late, which the scripted source (answering
##     at once) cannot show, and the only way to deliver an answer for a
##     replaced load, one inside the batch of a reload, one after the panel
##     was disposed, or one answer twice (no other seam source holds a
##     change's reads: `PendingDataSource` never answers them).
## - `PendingDataSource` and `FailingDataSource` are the seam's state sources.
## - `AnsweringSource`, a scripted source whose diff or file hunks answer as
##   the test says: a live server's answers that the scripted source never
##   gives (a failed read, a route this server does not provide, a capture
##   that did not finish, a session the server does not know); here, what
##   the panel shows for each.
## - `ScriptedTestRunSource` (through `changesTestsFixture`) is the
##   prototypes' production source for the Tests tab's runs per platform: the
##   proposed test-run reads are not served yet and a press may not reach a
##   server, so the tab's cells, its presses and their receipts are read and
##   answered through it; its record is what the request tests read, and
##   `neverAnswered` holds a press as sent (`Sending…`).
##
## Expected values are written out by hand from the invented plan, diffs and
## runs (`synthetic_changes.nim`, `synthetic_test_runs.nim`), never computed
## through the parsers or the reducer. The
## readiness marks run on `FakeAsyncContext`; nothing reads wall time.

import std/[options, os, strutils, unittest]
import isonim/core/[batch, computation, owner, signals]
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents/agent_harbor/[review_record, test_runs]
import nim_agents_isonim_viewmodels

const Minus = "\xE2\x88\x92"

proc inner(source: StandInDataSource): ScriptedActionSource =
  ## The scripted source the stand-in stands in front of.
  ScriptedActionSource(source.over)

proc heldChanges(): StandInDataSource =
  ## The `populated` change behind the stand-in source, nothing held yet.
  let scripted = ScriptedActionSource(changesFixture("populated"))
  newStandInDataSource(standInSourceParams(label = scripted.label, over = scripted))

proc releaseFrom[T](held: HeldCalls[T]; first = 0; last = -1) =
  ## The held reads `first .. last` (`-1`: to the end), in order, each
  ## answered as the stand-in answers it now (one answered before is
  ## delivered again).
  let upTo = if last < 0: held.high else: last
  for i in first .. upTo: held.release(i)

proc failLoad(source: StandInDataSource; load: StandInLoad; reason: string) =
  ## `load` fails with `reason` (`""`: answers again), read when the read
  ## answers. The stand-in has one `failure` for every failing load, so the
  ## latest reason is the one each failing load answers.
  if reason.len > 0:
    source.failure = reason
    source.failing.incl load
  else: source.failing.excl load

proc changesOver(fixture: string): ChangesVM =
  result = newChangesVM(changesFixture(fixture), relayScope())
  result.load()

proc tabLine(vm: ChangesVM): seq[string] =
  ## `Label count`, the active tab starred.
  for t in vm.tabs:
    result.add (if t.active: "*" else: "") & t.label & " " & $t.count

proc cardLine(vm: ChangesVM): seq[string] =
  ## `tier | title | state [role]`.
  for c in vm.specCards:
    result.add $c.tier & " | " & c.title & " | " & c.stateText & " [" & c.stateRole & "]"

proc keyOf(vm: ChangesVM; title: string): string =
  for c in vm.specCards:
    if c.title == title: return c.key
  ""

proc paths(vm: ChangesVM): seq[string] =
  for row in vm.files: result.add row.file.path

proc wholeFileReads(source: StandInDataSource): seq[string] =
  ## `path@snapshot id` of each whole-file read the stand-in holds, in call
  ## order.
  for i in 0 .. source.heldFileContents.high:
    let r = source.heldFileContents.request(i)
    result.add r.path & "@" & r.snapshotId

proc standInOver(diff: ChangeDiff; files: seq[(string, string)] = @[]): StandInDataSource =
  ## A task with no plan whose change is `diff` at the head's snapshot, with
  ## `files` (path, text) served there, its whole-file reads held.
  let scripted = newScriptedActionSource("invented change: one spec file")
  scripted.addDiff(RelaySessionId, SinceMain, diff, snapshot = RelayHeadSnapshot)
  for (path, text) in files:
    scripted.addFileContent(RelaySessionId, RelayHeadSnapshot, path, text)
  newStandInDataSource(standInSourceParams(
    label = scripted.label, over = scripted, holding = {slFileContent}))

suite "the tabs":
  test "test_changes_vm_tab_order: Spec Changes, Tests, Implementation Details, Code, opening on the first with content":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.state.val == asReady
      check vm.tabLine == @["*Spec Changes 8", "Tests 5", "Implementation Details 6", "Code 9"]
      var compact: seq[string]
      for t in vm.tabs: compact.add t.compactLabel
      check compact == @["Specs", "Tests", "Details", "Code"]
      # No spec change in the plan or the diff: it opens on Tests.
      let codeOnly = changesOver("no-spec-changes")
      check codeOnly.tabLine == @["Spec Changes 0", "*Tests 2", "Implementation Details 1", "Code 1"]
      check codeOnly.activeTab.val == rtTests
      # Nothing anywhere: the first tab, saying so.
      let empty = changesOver("empty")
      check empty.activeTab.val == rtSpecChanges
      check empty.notice == NoSpecChangesText
      empty.selectTab(rtCode)
      check empty.notice == NoChangesText
      check empty.summaryLine == NoChangesText
      check empty.rollUp(ended = true) == ""
      vm.dispose()
      codeOnly.dispose()
      empty.dispose()
      disposeRoot()

  test "the reader's tab, cards and filter survive a restart":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.activeTab.val == rtSpecChanges
      let key = vm.keyOf("specs/Relay-Metrics.md")
      vm.toggleCard(key)
      vm.selectTab(rtCode)
      vm.setFilter(sfAdded)
      vm.restart()
      check vm.state.val == asReady
      check vm.activeTab.val == rtCode
      check vm.filter.val == sfAdded
      var open: seq[string]
      for c in vm.specCards:
        if c.open: open.add c.title
      check open == @["specs/Relay-Metrics.md"]
      vm.dispose()
      disposeRoot()

  test "a task with no plan shows Spec Changes from the diff, and Code":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("no-plan")
      check not vm.hasPlan
      check vm.tabLine == @["*Spec Changes 5", "Code 9"]
      check vm.cardLine == @[
        "requirements | RELAY-AREQ2 Bounded queues | modified [quiet]",
        "requirements | RELAY-AREQ4 Shed the oldest frame | added [quiet]",
        "governance | AGENTS.md | modified [quiet]",
        "specs | specs/Relay-Backpressure.md | approval not recorded [quiet]",
        "specs | specs/Relay-Metrics.md | approval not recorded [quiet]"]
      for c in vm.specCards: check c.summary == ""
      check vm.milestoneChoices == @[("", "All milestones")]
      vm.dispose()
      disposeRoot()

  test "a milestone narrows every tab":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.milestoneChoices == @[("", "All milestones"),
        ("RB-M1", "RB-M1: Specify the backpressure contract"),
        ("RB-M2", "RB-M2: Report queue depth and slow stations"),
        ("RB-M3", "RB-M3: Document the operator runbook")]
      vm.selectMilestone("RB-M1")
      check vm.tabLine == @["*Spec Changes 5", "Tests 2", "Implementation Details 4", "Code 9"]
      vm.selectMilestone("")
      check vm.tabLine[0] == "*Spec Changes 8"
      vm.dispose()
      disposeRoot()

suite "Spec Changes":
  test "three tiers: requirements and governance from the diff, then the record's entries":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.cardLine == @[
        "requirements | RELAY-AREQ2 Bounded queues | modified [quiet]",
        "requirements | RELAY-AREQ4 Shed the oldest frame | added [quiet]",
        "governance | AGENTS.md | modified [quiet]",
        "specs | specs/Relay-Backpressure.md | approved 2027-01-12 by Dana Reyes (feedback fb-relay-1) [success]",
        "specs | specs/Relay-Glossary.md | editorial [quiet]",
        "specs | specs/Relay-Metrics.md | pending [warning]",
        "specs | specs/Relay-Ports.md | pending [warning]",
        "specs | specs/Relay-Retention.md | approved 2027-01-13 by Sam Okafor (relayed by relay-manager) [success]"]
      var approvable: seq[string]
      for c in vm.specCards:
        if c.canApprove: approvable.add c.title
      check approvable == @["specs/Relay-Metrics.md"]
      vm.dispose()
      disposeRoot()

  test "malformed and unstructured records are never shown approved":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("malformed")
      var specs: seq[string]
      for line in vm.cardLine:
        if line.startsWith("specs"): specs.add line
      check specs == @[
        "specs | specs/Relay-Ports.md | malformed: missing summary [error]",
        "specs | specs/Relay-Retention.md | malformed: approval [error]",
        "specs | specs/Relay-Metrics.md | malformed: approval [error]",
        "specs | specs/Relay-Legacy.md | approval not recorded [quiet]"]
      for c in vm.specCards: check not c.canApprove
      vm.dispose()
      disposeRoot()

  test "Summary and Diff: a card's own hunks, and its spec file's":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      let areq = vm.keyOf("RELAY-AREQ4 Shed the oldest frame")
      vm.toggleDiff(areq)
      check vm.specCards[1].showsDiff
      check vm.cardDiff(areq).len == 1
      # A spec file's hunks are loaded with the record (tiers 1 and 2 are
      # read from them); another file's only when the reader opens it.
      let entry = vm.keyOf("specs/Relay-Backpressure.md")
      check vm.fileDiff("specs/Relay-Backpressure.md").state == fdLoaded
      check vm.fileDiff("src/relay/queue.py").state == fdNotLoaded
      check vm.cardDiff(entry).len == 1
      check vm.cardDiff(entry)[0].lines[1].text ==
        "Every relay queue holds at most 512 frames."
      vm.dispose()
      disposeRoot()

  test "approve, request changes, revert: each through the seam, the record read again":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(changesFixture("populated"))
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check not vm.approve(vm.keyOf("specs/Relay-Ports.md"))   # no request open
      check vm.approve(vm.keyOf("specs/Relay-Metrics.md"))
      check "specs | specs/Relay-Metrics.md | approved " & ScriptedApprovalDate &
        " by operator (feedback fb-relay-7) [success]" in vm.cardLine
      let ports = vm.keyOf("specs/Relay-Ports.md")
      vm.openRequestChanges(ports)
      check vm.specCards[6].requestOpen
      check not vm.submitRequestChanges()                     # nothing typed
      vm.setRequestText("Name the old port too.")
      check vm.submitRequestChanges()
      check vm.requestRevert(vm.keyOf("specs/Relay-Glossary.md"))
      check vm.confirmRevert()
      check vm.keyOf("specs/Relay-Glossary.md") == ""
      check vm.tabLine[0] == "*Spec Changes 7"
      check source.record == @[
        "approve-spec-change task=relay-backpressure request=fb-relay-7 milestone=RB-M2 " &
          "spec=specs/Relay-Metrics.md",
        "request-spec-changes task=relay-backpressure milestone=RB-M2 " &
          "spec=specs/Relay-Ports.md text=\"Name the old port too.\"",
        "revert-spec-change task=relay-backpressure milestone=RB-M1 spec=specs/Relay-Glossary.md"]
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_revert_confirm: Undo / Revert asks first; nothing is sent until the reader confirms":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(changesFixture("populated"))
      let vm = newChangesVM(source, relayScope())
      vm.load()
      let glossary = vm.keyOf("specs/Relay-Glossary.md")
      let ports = vm.keyOf("specs/Relay-Ports.md")
      proc confirming(): seq[string] =
        for c in vm.specCards:
          if c.confirmingRevert: result.add c.title
      # Pressed: the card asks, and nothing reaches the seam.
      check vm.requestRevert(glossary)
      check vm.revertCard.val == glossary
      check confirming() == @["specs/Relay-Glossary.md"]
      check source.record.len == 0
      check vm.tracker.sentCount == 0
      # Declined: the question goes, still nothing sent.
      vm.cancelRevert()
      check confirming().len == 0
      check not vm.confirmRevert()                 # nothing asks any more
      check source.record.len == 0
      # One card asks at a time: a second press moves the question.
      check vm.requestRevert(glossary)
      check vm.requestRevert(ports)
      check confirming() == @["specs/Relay-Ports.md"]
      check source.record.len == 0
      # Only a spec card reverts; a requirement's card from the diff does not.
      check not vm.requestRevert(vm.specCards[0].key)
      check confirming() == @["specs/Relay-Ports.md"]
      # The question is the reader's: it survives a restart.
      vm.restart()
      check confirming() == @["specs/Relay-Ports.md"]
      check source.record.len == 0
      # Confirmed: exactly one revert, of the card that asked.
      check vm.confirmRevert()
      check confirming().len == 0
      check source.record == @[
        "revert-spec-change task=relay-backpressure milestone=RB-M2 spec=specs/Relay-Ports.md"]
      check vm.keyOf("specs/Relay-Ports.md") == ""   # reverted: the card is gone
      check not vm.confirmRevert()
      check source.record.len == 1
      vm.dispose()
      disposeRoot()

  test "a revert's states: reverting while the seam holds it, failed with the reason; a gone card sends nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(changesFixture("populated"))
      source.script.setRule(oaRevertSpecChange, neverAnswered())
      let vm = newChangesVM(source, relayScope())
      vm.load()
      proc cardOf(title: string): SpecCardView =
        for c in vm.specCards:
          if c.title == title: return c
      let glossary = vm.keyOf("specs/Relay-Glossary.md")
      check vm.requestRevert(glossary)
      check vm.confirmRevert()
      check cardOf("specs/Relay-Glossary.md").action == astSubmitting
      check cardOf("specs/Relay-Glossary.md").actionKind == oaRevertSpecChange
      # While it is in flight the card cannot ask again.
      check not vm.requestRevert(glossary)
      check not cardOf("specs/Relay-Glossary.md").confirmingRevert
      check source.record.len == 1
      # A refused revert keeps the card, failed with the seam's reason.
      source.script.setRule(oaRevertSpecChange, failedWith("the plan changed on the server"))
      let ports = vm.keyOf("specs/Relay-Ports.md")
      check vm.requestRevert(ports)
      check vm.confirmRevert()
      check cardOf("specs/Relay-Ports.md").action == astFailed
      check cardOf("specs/Relay-Ports.md").actionKind == oaRevertSpecChange
      check cardOf("specs/Relay-Ports.md").actionReason == "the plan changed on the server"
      check source.record.len == 2
      # A card that left the record while it asked: confirming sends nothing.
      source.script.setRule(oaRevertSpecChange, confirmed())
      let metrics = vm.keyOf("specs/Relay-Metrics.md")
      check vm.requestRevert(metrics)
      var gone = source.reviews[0][1]
      for m in gone.record.milestones.mitems:
        var kept: seq[SpecChange]
        for c in m.specChanges:
          if c.spec != "specs/Relay-Metrics.md": kept.add c
        m.specChanges = kept
      source.reviews[0][1] = gone
      vm.restart()
      check vm.keyOf("specs/Relay-Metrics.md") == ""
      check not vm.confirmRevert()
      check vm.revertCard.val == ""
      check source.record.len == 2
      vm.dispose()
      disposeRoot()

  test "a confirmed write rereads the record and leaves a file's load in flight":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.state.val == asReady
      source.holding.incl slFileDiff
      vm.selectFile("src/relay/queue.py")
      check vm.fileDiff("src/relay/queue.py").state == fdLoading
      check vm.approve(vm.keyOf("specs/Relay-Metrics.md"))
      check "specs | specs/Relay-Metrics.md | approved " & ScriptedApprovalDate &
        " by operator (feedback fb-relay-7) [success]" in vm.cardLine
      # The file's answer, arriving after the record was read again, is shown.
      check source.heldFileDiffs.len == 1
      source.heldFileDiffs.release(0)
      check vm.fileDiff("src/relay/queue.py").state == fdLoaded
      check vm.fileDiff("src/relay/queue.py").file.hunks.len == 2
      vm.dispose()
      disposeRoot()

  test "staged cards sit in their tiers, and are applied or discarded":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(changesFixture("staged"))
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.cardLine[0 .. 4] == @[
        "requirements | RELAY-AREQ2 Bounded queues | modified [quiet]",
        "requirements | RELAY-AREQ4 Shed the oldest frame | added [quiet]",
        "requirements | RELAY-AREQ5 Tell the probe when frames are shed | staged [warning]",
        "governance | AGENTS.md | modified [quiet]",
        "governance | .ah/autonomy.md | staged [warning]"]
      check vm.specCards[2].origin == "operator-distilled"
      check vm.applyStaged(vm.specCards[2].key)
      check vm.discardStaged(vm.keyOf(".ah/autonomy.md"))
      check not vm.applyStaged(vm.keyOf("AGENTS.md"))         # not staged
      check vm.cardLine[0 .. 3] == @[
        "requirements | RELAY-AREQ2 Bounded queues | modified [quiet]",
        "requirements | RELAY-AREQ4 Shed the oldest frame | added [quiet]",
        "requirements | RELAY-AREQ5 Tell the probe when frames are shed | added [quiet]",
        "governance | AGENTS.md | modified [quiet]"]
      check source.record == @[
        "apply-staged task=relay-backpressure spec=specs/Relay-Backpressure.md",
        "discard-staged task=relay-backpressure spec=.ah/autonomy.md"]
      vm.dispose()
      disposeRoot()

  test "a write to a source without actions is shown failed, never sent":
    createRoot proc(disposeRoot: proc()) =
      let inner = ScriptedActionSource(changesFixture("populated"))
      let vm = newChangesVM(newStandInDataSource(standInSourceParams(
        label = "read only", over = inner, noActions = true)), relayScope())
      vm.load()
      let key = vm.keyOf("specs/Relay-Metrics.md")
      check vm.approve(key)
      var card: SpecCardView
      for c in vm.specCards:
        if c.key == key: card = c
      check card.action == astFailed
      check card.actionReason == "the data source 'read only' does not provide operator actions"
      check card.stateText == "pending"
      check inner.record.len == 0
      vm.dispose()
      disposeRoot()

suite "Tests and Implementation Details":
  test "tests by milestone, failing first, statuses by their leading token":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      var lines: seq[string]
      for g in vm.tests:
        for e in g.entries:
          lines.add g.milestoneId & " " & e.testName & " " & $e.status &
            (if e.annotation.len > 0: " (" & e.annotation & ")" else: "")
      check lines == @[
        "RB-M2 test_depth_metric_reports_each_queue failing",
        "RB-M2 test_slow_station_is_told_to_slow_down pending",
        "RB-M1 test_queue_bound_holds passing",
        "RB-M1 test_oldest_frame_is_shed passing (2027-01-12 (review) at e4f5a6b)",
        "RB-M3 test_runbook_links_resolve pending"]
      let passing = changesOver("all-passing")
      for g in passing.tests:
        for e in g.entries: check e.status == vsPassing
      let pending = changesOver("all-pending")
      for g in pending.tests:
        for e in g.entries: check e.status == vsPending
      vm.dispose()
      passing.dispose()
      pending.dispose()
      disposeRoot()

  test "implementation details as written, with key source files":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      let d = vm.details
      check d.len == 2
      check d[0].milestoneId == "RB-M1"
      check d[0].notes.startsWith("The queue keeps its frames in arrival order:\n- =RelayQueue.push=")
      check d[0].keySourceFiles[0].path == "src/relay/queue.py"
      check d[0].keySourceFiles[0].purpose == "the bounded queue and its shedding."
      check d[1].notes == "The depth gauge is read when the metrics endpoint is scraped."
      vm.dispose()
      disposeRoot()

suite "Code":
  test "files: key source files first, committed and uncommitted marks, the summary":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      vm.selectTab(rtCode)
      var rows: seq[string]
      for row in vm.files:
        rows.add $row.file.status & " " & row.file.path & " " & row.counts & " " &
          $row.file.origin & (if row.key: " key" else: "") & (if row.file.binary: " binary" else: "")
      check rows == @[
        "M src/relay/queue.py +5 " & Minus & "1 both key",
        "A tests/test_queue.py +3 " & Minus & "0 uncommitted key",
        "M AGENTS.md +1 " & Minus & "0 committed",
        "M specs/Relay-Backpressure.md +5 " & Minus & "1 committed",
        "M specs/Relay-Metrics.md +1 " & Minus & "0 committed",
        "R src/relay/backlog.py +1 " & Minus & "1 committed",
        "D src/relay/old_buffer.py +0 " & Minus & "2 committed",
        "A docs/backpressure.png +0 " & Minus & "0 committed binary",
        "A src/relay/transports/websocket/framing/compression/deflate/window/encoder.py +2 " &
          Minus & "0 committed"]
      check vm.summaryLine == "9 files changed +18 " & Minus & "5"
      check vm.rollUp(ended = true) == "9 files +18 " & Minus & "5"
      check vm.rollUp(ended = false) == ""
      check vm.notice == ""
      vm.dispose()
      disposeRoot()

  test "filter and search; nothing matching says so":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      vm.setFilter(sfAdded)
      check vm.paths == @["tests/test_queue.py", "docs/backpressure.png",
        "src/relay/transports/websocket/framing/compression/deflate/window/encoder.py"]
      vm.setFilter(sfAll)
      vm.setQuery("RELAY/")
      check vm.paths == @["src/relay/queue.py", "src/relay/backlog.py",
        "src/relay/old_buffer.py",
        "src/relay/transports/websocket/framing/compression/deflate/window/encoder.py"]
      vm.setQuery("buffer.py")      # a rename's old path matches too
      check vm.paths == @["src/relay/backlog.py", "src/relay/old_buffer.py"]
      vm.setQuery("no such file")
      check vm.paths.len == 0
      check vm.filesNotice == NoMatchingFilesText
      vm.dispose()
      disposeRoot()

  test "a file's diff: not loaded, loaded with both origins' hunks, binary; prev and next":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.fileDiff("src/relay/queue.py").state == fdNotLoaded
      check vm.fileDiff("docs/backpressure.png").state == fdBinary
      vm.selectFile("src/relay/queue.py")
      let loaded = vm.fileDiff("src/relay/queue.py")
      check loaded.state == fdLoaded
      check loaded.file.hunks.len == 2
      check loaded.file.hunks[0].origin == coCommitted
      check loaded.file.hunks[1].origin == coUncommitted
      check vm.selectedPosition == "1 of 9"
      check vm.stepFile(1)
      check vm.selectedFile.val == "tests/test_queue.py"
      check vm.selectedPosition == "2 of 9"
      check vm.fileDiff("tests/test_queue.py").state == fdLoaded
      check vm.stepFile(-1)
      check not vm.stepFile(-1)
      check vm.selectedFile.val == "src/relay/queue.py"
      vm.openInEditor("src/relay/queue.py")
      check vm.editorRequest.val == "src/relay/queue.py"
      check vm.editorRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "the base selector: the merge base or the session's own diff":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      var labels: seq[string]
      for b in vm.bases: labels.add b.label
      check labels == @["Since main", "Session changes"]
      check vm.baseLabel == "Since main"
      vm.selectTab(rtCode)
      vm.selectBase("session")
      check vm.baseLabel == "Session changes"
      check vm.paths == @["src/relay/queue.py", "tests/test_queue.py"]
      check vm.summaryLine == "2 files changed +5 " & Minus & "0"
      check vm.activeTab.val == rtCode
      vm.dispose()
      disposeRoot()

  test "three hundred files":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("code-long")
      check vm.files.len == 300
      check vm.summaryLine == "300 files changed +600 " & Minus & "300"
      vm.dispose()
      disposeRoot()

suite "the keyboard":
  test "test_changes_vm_keyboard_focus: Down and Up walk the cards in the order drawn, and stop at the ends":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      var keys: seq[string]
      for c in vm.specCards: keys.add c.key
      check keys.len > 2
      check vm.focusables == keys
      check vm.focus.val == ""
      check vm.focusPrevious()
      check vm.focus.val == keys[^1]
      vm.focus.val = ""
      for i in 0 ..< keys.len:
        check vm.focusNext()
        check vm.focus.val == keys[i]
      check not vm.focusNext()
      check vm.focus.val == keys[^1]
      for i in countdown(keys.high - 1, 0):
        check vm.focusPrevious()
        check vm.focus.val == keys[i]
      check not vm.focusPrevious()
      var focused: seq[string]
      for c in vm.specCards:
        if c.focused: focused.add c.key
      check focused == @[keys[0]]
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_keyboard_toggle: Enter opens and closes the card the keyboard is on, and only it":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check not vm.toggleFocused()
      check vm.focusNext()
      check vm.focusNext()
      let key = vm.focus.val
      check vm.toggleFocused()
      var open: seq[string]
      for c in vm.specCards:
        if c.open: open.add c.key
      check open == @[key]
      check vm.toggleFocused()
      open = @[]
      for c in vm.specCards:
        if c.open: open.add c.key
      check open.len == 0
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_keyboard_files: in Code the keyboard walks the files, and Enter selects and unselects one":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      vm.selectTab(rtCode)
      check vm.focusables == vm.paths
      check vm.focusNext()
      check vm.focusNext()
      let path = vm.focus.val
      check path == vm.paths[1]
      check vm.files[1].focused and not vm.files[0].focused
      check vm.toggleFocused()
      check vm.selectedFile.val == path
      check vm.toggleFocused()
      check vm.selectedFile.val == ""
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_keyboard_tabs: Right and Left step the tabs, clear the keyboard's item, and stop at the ends; Tests focuses its entries":
    # CTF-P4 step 7a (the P4 study's D26): the Tests tab, which focused
    # nothing while its rows did not open, now focuses its Verification
    # entries in the order drawn.
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.focusNext()
      check vm.activeTab.val == rtSpecChanges
      check not vm.stepTab(-1)
      check vm.stepTab(1)
      check vm.activeTab.val == rtTests
      check vm.focus.val == ""
      check vm.focusables == @["RB-M2:test_depth_metric_reports_each_queue",
                               "RB-M2:test_slow_station_is_told_to_slow_down",
                               "RB-M1:test_queue_bound_holds",
                               "RB-M1:test_oldest_frame_is_shed",
                               "RB-M3:test_runbook_links_resolve"]
      check vm.focusNext()
      check vm.focus.val == "RB-M2:test_depth_metric_reports_each_queue"
      check vm.stepTab(1)
      check vm.stepTab(1)
      check vm.activeTab.val == rtCode
      check not vm.stepTab(1)
      check vm.activeTab.val == rtCode
      vm.dispose()
      disposeRoot()

  test "the keyboard's item survives a restart":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      check vm.focusNext()
      let key = vm.focus.val
      vm.restart()
      check vm.focus.val == key
      var focused = ""
      for c in vm.specCards:
        if c.focused: focused = c.key
      check focused == key
      vm.dispose()
      disposeRoot()

suite "a reload and the answers still out":
  # A changing question this panel does not have: the record and the diff
  # are asked again by each `load`; the spec and governance files' hunks,
  # and the files the reader opens, for each answer of the diff, a new
  # answer every time, never one asked before.
  const queue = "src/relay/queue.py"
  const backpressure = "specs/Relay-Backpressure.md"

  test "a write confirmed after the panel was disposed reads nothing again":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.state.val == asReady
      source.inner.script.setRule(oaApproveSpecChange, neverAnswered())
      let key = vm.keyOf("specs/Relay-Metrics.md")
      check vm.approve(key)
      let tracker = vm.tracker
      let revision = vm.revision.val
      source.holding.incl slReviewRecord
      vm.dispose()
      source.inner.script.settle(0, ok = true)
      # The shared tracker records the receipt; the disposed panel asks for
      # no record.
      check tracker.submitting.len == 0
      check source.heldReviewRecords.len == 0
      check vm.revision.val == revision
      disposeRoot()

  test "a read answered after the panel was disposed moves nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slReviewRecord
      source.holding.incl slChangeDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.state.val == asLoading
      let revision = vm.revision.val
      vm.dispose()
      source.heldReviewRecords.releaseFrom()
      source.heldChangeDiffs.releaseFrom()
      check vm.revision.val == revision
      check not vm.hasPlan
      # A file the reader opened, answered after the panel was disposed.
      let files = heldChanges()
      let reader = newChangesVM(files, relayScope())
      reader.load()
      check reader.state.val == asReady
      files.holding.incl slFileDiff
      reader.selectFile(queue)
      check reader.fileDiff(queue).state == fdLoading
      let shown = reader.revision.val
      reader.dispose()
      files.heldFileDiffs.releaseFrom()
      check reader.revision.val == shown
      disposeRoot()

  test "a spec file's hunks asked for a replaced load write nothing, inside the reload's batch or after it":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      let first = source.heldFileDiffs.len
      check first > 0
      check vm.state.val == asLoading
      check vm.fileDiff(backpressure).state == fdLoading
      batch proc() =
        vm.load()
        source.heldFileDiffs.release(0)              # the first load's, in the reload's batch
      check source.heldFileDiffs.len == 2 * first
      check vm.state.val == asLoading
      check vm.fileDiff(backpressure).state == fdLoading
      for row in vm.files: check vm.fileDiff(row.file.path).state != fdLoaded
      let revision = vm.revision.val
      source.heldFileDiffs.releaseFrom(1, first - 1)   # the first load's, after it
      check vm.revision.val == revision
      check vm.fileDiff(backpressure).state == fdLoading
      source.heldFileDiffs.releaseFrom(first)      # the reload's own
      check vm.state.val == asReady
      check vm.fileDiff(backpressure).state == fdLoaded
      vm.dispose()
      disposeRoot()

  test "a reload while a file the reader opened loads asks it again for the new diff":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      let vm = newChangesVM(source, relayScope())
      vm.load()
      source.holding.incl slFileDiff
      vm.selectFile(queue)
      check source.heldFileDiffs.len == 1
      vm.load()
      check vm.fileDiff(queue).state == fdLoading
      source.heldFileDiffs.release(0)                # asked for the diff the reload replaced
      check vm.fileDiff(queue).state == fdLoading
      source.heldFileDiffs.releaseFrom(1)
      check vm.state.val == asReady
      check vm.fileDiff(queue).state == fdLoaded
      check vm.fileDiff(queue).file.hunks.len == 2
      # The same inside the reload's batch.
      vm.selectFile("tests/test_queue.py")
      check vm.fileDiff("tests/test_queue.py").state == fdLoading
      let before = source.heldFileDiffs.len
      batch proc() =
        vm.load()
        source.heldFileDiffs.release(before - 1)
      check vm.fileDiff("tests/test_queue.py").state == fdLoading
      source.heldFileDiffs.releaseFrom(before)
      check vm.fileDiff("tests/test_queue.py").state == fdLoaded
      vm.dispose()
      disposeRoot()

  test "a base selected while a load is out, or moved away and back in one batch, shows its own diff":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slChangeDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      vm.selectBase("session")
      source.heldChangeDiffs.releaseFrom()
      check vm.state.val == asReady
      check vm.baseLabel == "Session changes"
      check vm.paths == @["src/relay/queue.py", "tests/test_queue.py"]
      let shown = changesOver("populated")
      shown.selectTab(rtCode)
      let paths = shown.paths
      batch proc() =
        shown.selectBase("session")
        shown.selectBase(MergeBase)
      check shown.state.val == asReady
      check shown.baseLabel == "Since main"
      check shown.paths == paths
      vm.dispose()
      shown.dispose()
      disposeRoot()

  test "a reload or a restart inside a batch over a source that answers at once":
    createRoot proc(disposeRoot: proc()) =
      let vm = changesOver("populated")
      let tabs = vm.tabLine
      batch proc() = vm.load()
      check vm.state.val == asReady
      check vm.tabLine == tabs
      check vm.fileDiff(backpressure).state == fdLoaded
      batch proc() =
        vm.load()
        vm.restart()
      check vm.state.val == asReady
      check vm.tabLine == tabs
      check vm.fileDiff(backpressure).state == fdLoaded
      vm.dispose()
      disposeRoot()

  test "a failed or a missing reload, then an older answer, writes nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      let first = source.heldFileDiffs.len
      source.failLoad(slReviewRecord, "the plan cannot be read")
      vm.load()
      check vm.state.val == asError
      check vm.error.val == "the plan cannot be read"
      let revision = vm.revision.val
      source.heldFileDiffs.releaseFrom(0, first - 1)   # the first load's spec files
      check vm.revision.val == revision
      check vm.state.val == asError
      # A record the source does not hold: a task with no plan, an answer.
      source.failLoad(slReviewRecord, "")
      source.inner.reviews = @[]
      vm.load()
      check vm.state.val == asLoading     # its spec files are held
      check not vm.hasPlan
      let missing = vm.revision.val
      source.heldFileDiffs.releaseFrom(first, 2 * first - 1)   # the failed load's
      check vm.revision.val == missing
      source.heldFileDiffs.releaseFrom(2 * first)
      check vm.state.val == asReady
      check vm.tabLine.len == 2
      vm.dispose()
      disposeRoot()

suite "answers out at a disposal, a base moved away and back, a reload's hunks":
  # Each case delivers what the suite above does not: spec files' hunks
  # still out when the panel is disposed, a base moved away and back in one
  # batch with the record and the diff held (one answer delivered inside the
  # batch, the replaced ones after the current ones), and what a reload
  # shows of the hunks already read.
  const backpressure = "specs/Relay-Backpressure.md"

  test "a spec file's hunks answered after the panel was disposed write nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.state.val == asLoading
      check source.heldFileDiffs.len > 0
      let revision = vm.revision.val
      vm.dispose()
      source.heldFileDiffs.releaseFrom()
      check vm.revision.val == revision
      disposeRoot()

  test "a base moved away and back in one batch, with the record and the diff held, shows its own diff":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slReviewRecord
      source.holding.incl slChangeDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      source.heldReviewRecords.releaseFrom()
      source.heldChangeDiffs.releaseFrom()
      check vm.state.val == asReady
      vm.selectTab(rtCode)
      let paths = vm.paths
      check vm.baseLabel == "Since main"
      # The other base's answers delivered inside the batch that moves away
      # and back.
      batch proc() =
        vm.selectBase("session")
        source.heldChangeDiffs.release(source.heldChangeDiffs.high)
        source.heldReviewRecords.release(source.heldReviewRecords.high)
        vm.selectBase(MergeBase)
      check vm.state.val == asLoading
      source.heldReviewRecords.release(source.heldReviewRecords.high)
      source.heldChangeDiffs.release(source.heldChangeDiffs.high)
      check vm.state.val == asReady
      check vm.baseLabel == "Since main"
      check vm.paths == paths
      # Moved away and back again, the replaced answers delivered after the
      # current ones.
      let asked = source.heldChangeDiffs.len
      batch proc() =
        vm.selectBase("session")
        vm.selectBase(MergeBase)
      check vm.state.val == asLoading
      let current = source.heldChangeDiffs.len - 1
      source.heldReviewRecords.release(source.heldReviewRecords.high)
      source.heldChangeDiffs.release(current)
      check vm.state.val == asReady
      let revision = vm.revision.val
      for i in asked ..< current: source.heldChangeDiffs.release(i)
      check vm.revision.val == revision
      check vm.baseLabel == "Since main"
      check vm.paths == paths
      vm.dispose()
      disposeRoot()

  test "a reload keeps a spec file's hunks shown until the new ones answer":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.fileDiff(backpressure).state == fdLoaded
      let hunks = vm.fileDiff(backpressure).file.hunks.len
      check hunks > 0
      source.holding.incl slFileDiff
      vm.load()
      check vm.state.val == asLoading
      check vm.fileDiff(backpressure).state == fdLoaded
      check vm.fileDiff(backpressure).file.hunks.len == hunks
      source.heldFileDiffs.releaseFrom()
      check vm.state.val == asReady
      check vm.fileDiff(backpressure).state == fdLoaded
      check vm.fileDiff(backpressure).file.hunks.len == hunks
      vm.dispose()
      disposeRoot()

suite "readiness marks":
  test "the panel's readiness marks, per load, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var marks: seq[int64]
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slReviewRecord
      source.holding.incl slChangeDiff
      source.holding.incl slFileDiff
      let vm = newChangesVM(source, relayScope())
      vm.load()
      clock.advance(10)
      marks.add vm.readiness.completeAt("changes-record")       # -1: not yet
      source.heldReviewRecords.release(0)
      marks.add vm.readiness.completeAt("changes-record")       # 10
      clock.advance(5)
      source.heldChangeDiffs.release(0)
      marks.add vm.readiness.completeAt("changes-diff")         # 15
      marks.add vm.readiness.firstAt("changes-spec-files")      # -1: none yet
      clock.advance(5)
      source.heldFileDiffs.release(0)
      marks.add vm.readiness.firstAt("changes-spec-files")      # 20
      source.heldFileDiffs.releaseFrom(1)
      marks.add vm.readiness.completeAt("changes-spec-files")   # 20
      check vm.state.val == asReady
      # A reload starts them again; a replaced load's answer, a diff that
      # cannot be read and a failed record mark nothing.
      vm.load()
      vm.load()
      source.heldReviewRecords.release(1)     # the replaced load's
      source.heldChangeDiffs.release(1)
      marks.add vm.readiness.completeAt("changes-record")       # -1
      marks.add vm.readiness.completeAt("changes-diff")         # -1
      # Each failure answers with its own reason: the stand-in fails every
      # failing load with its one `failure`, read when the call is released.
      source.failLoad(slReviewRecord, "the plan cannot be read")
      source.heldReviewRecords.release(2)
      source.failLoad(slChangeDiff, "the diff cannot be read")
      source.heldChangeDiffs.release(2)
      marks.add vm.readiness.completeAt("changes-record")       # -1: failed
      marks.add vm.readiness.completeAt("changes-diff")         # -1: unreadable
      marks.add vm.readiness.completeAt("changes-spec-files")   # -1
      vm.dispose()
      disposeRoot()
    check marks == @[-1'i64, 10, 15, -1, 20, 20, -1, -1, -1, -1, -1]

suite "load states":
  test "loading, an error, and a diff that cannot be read beside a readable record":
    createRoot proc(disposeRoot: proc()) =
      let loading = changesOver("loading")
      check loading.state.val == asLoading
      check loading.notice == ChangesLoadingNotice
      let failing = changesOver("error")
      check failing.state.val == asError
      check failing.error.val == ChangesErrorText
      let noDiff = newScriptedActionSource("a plan whose diff cannot be read")
      noDiff.reviews.add (RelayTaskId, TaskReview(record: relayRecord(), hasPlan: true))
      let vm = newChangesVM(noDiff, relayScope())
      vm.load()
      check vm.state.val == asReady
      check vm.tabLine[1] == "Tests 5"
      vm.selectTab(rtCode)
      check vm.notice == NoDiffDataText
      check vm.summaryLine == NoDiffDataText
      check vm.rollUp(ended = true) == ""
      loading.dispose()
      failing.dispose()
      vm.dispose()
      disposeRoot()

suite "requirement cards read from the spec file whole":
  # Tier 1 names a card by the requirement its changed lines stand under in
  # the spec file read whole: the file after the change is read
  # (`loadFileContent`) and the file before it is that file with its hunks
  # undone. The panel is loading until those reads answer, then draws the
  # cards once; a read that fails or cannot be made gives that file's lines
  # the card whose requirement is unknown, titled by its path.
  const fallback = @[
    "requirements | specs/Relay-Backpressure.md | modified [quiet]",
    "requirements | specs/Relay-Metrics.md | modified [quiet]",
    "governance | AGENTS.md | modified [quiet]"]
  const named = @[
    "requirements | RELAY-AREQ2 Bounded queues | modified [quiet]",
    "requirements | RELAY-AREQ4 Shed the oldest frame | added [quiet]",
    "governance | AGENTS.md | modified [quiet]"]
  const reads = @[
    "specs/Relay-Backpressure.md@" & RelayHeadSnapshot.id,
    "specs/Relay-Metrics.md@" & RelayHeadSnapshot.id]

  test "the tiers show loading until the reads answer, then the cards once":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      # What a view draws: the loading notice until the panel is ready,
      # then the cards.
      var drawn: seq[seq[string]]
      createEffect proc() =
        if vm.state.val == asReady: drawn.add vm.cardLine
      vm.load()
      check vm.state.val == asLoading
      check vm.notice == ChangesLoadingNotice
      check vm.specCards.len == 0
      check source.wholeFileReads == reads
      source.heldFileContents.release(0)
      check vm.state.val == asLoading
      check vm.specCards.len == 0
      source.heldFileContents.release(1)
      check vm.state.val == asReady
      check vm.activeTab.val == rtSpecChanges
      check vm.cardLine[0 .. 2] == named
      # Every drawing of the cards was the named one: none was drawn with
      # the fallback first.
      check drawn.len > 0
      for lines in drawn: check lines.len == 8 and lines[0 .. 2] == named
      vm.dispose()
      disposeRoot()

  test "a source that cannot read files whole gives the fallback at once":
    createRoot proc(disposeRoot: proc()) =
      let inner = ScriptedActionSource(changesFixture("populated"))
      let vm = newChangesVM(newStandInDataSource(standInSourceParams(
        label = "no file contents", over = inner, noFileContents = true)), relayScope())
      vm.load()
      check vm.state.val == asReady
      check vm.error.val == ""
      check vm.tabLine[0] == "*Spec Changes 8"
      check vm.cardLine[0 .. 2] == fallback
      vm.dispose()
      disposeRoot()

  test "a read that fails gives the fallback at once":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.failLoad(slFileContent, "the file is gone")
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.state.val == asReady
      check vm.error.val == ""
      check vm.cardLine[0 .. 2] == fallback
      vm.dispose()
      disposeRoot()

  test "a read that never answers keeps the tiers loading":
    createRoot proc(disposeRoot: proc()) =
      # No limit: the wait is unbounded, as the panel's wait for its diff
      # read is (the "loading" fixture's `PendingDataSource`).
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check source.heldFileContents.len == 2
      source.heldFileContents.release(0)
      check vm.state.val == asLoading
      check vm.notice == ChangesLoadingNotice
      check vm.specCards.len == 0
      check vm.tabLine[0] == "*Spec Changes 0"
      check source.heldFileContents.pending == 1
      vm.dispose()
      disposeRoot()

  test "a hunk whose context does not match the file read gives that file the fallback":
    createRoot proc(disposeRoot: proc()) =
      # The file read has one line more at its top than the file the hunk
      # was made against, so its context lines are not at their numbers.
      let source = ScriptedActionSource(changesFixture("no-plan"))
      for entry in source.fileContents.mitems:
        if entry[2] == "specs/Relay-Backpressure.md":
          entry[3] = "An inserted first line.\n" & entry[3]
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check vm.state.val == asReady
      check vm.cardLine == @[
        "requirements | specs/Relay-Backpressure.md | modified [quiet]",
        "governance | AGENTS.md | modified [quiet]",
        "specs | specs/Relay-Backpressure.md | approval not recorded [quiet]",
        "specs | specs/Relay-Metrics.md | approval not recorded [quiet]"]
      vm.dispose()
      disposeRoot()

  test "a file read whole for a replaced diff, after a base change or a reload, moves nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check source.heldFileContents.len == 2
      # Away and back: the merge base's diff answers again, and its spec
      # files are read again for that answer.
      vm.selectBase("session")
      check source.heldFileContents.len == 2   # no spec file in that diff
      check vm.state.val == asReady
      vm.selectBase(MergeBase)
      check source.heldFileContents.len == 4
      let revision = vm.revision.val
      source.heldFileContents.releaseFrom(0, 1)
      check vm.revision.val == revision
      check vm.state.val == asLoading
      # A reload replaces the second answer's reads too.
      vm.load()
      check source.heldFileContents.len == 6
      let reloaded = vm.revision.val
      source.heldFileContents.releaseFrom(2, 3)
      check vm.revision.val == reloaded
      check vm.state.val == asLoading
      source.heldFileContents.releaseFrom(4)
      check vm.state.val == asReady
      check vm.cardLine[0 .. 2] == named
      vm.dispose()
      disposeRoot()

  test "a file read whole answered after the panel was disposed moves nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check source.heldFileContents.len == 2
      let revision = vm.revision.val
      vm.dispose()
      source.heldFileContents.releaseFrom()
      check vm.revision.val == revision
      disposeRoot()

  test "each changed spec file is read after the change, at the diff's snapshot by its id or content id; a deleted one is not read":
    createRoot proc(disposeRoot: proc()) =
      const moved = """diff --git a/specs/Old-Name.md b/specs/New-Name.md
similarity index 90%
rename from specs/Old-Name.md
rename to specs/New-Name.md
index 1111111..2222222 100644
--- a/specs/Old-Name.md
+++ b/specs/New-Name.md
@@ -1,1 +1,1 @@
-The old text.
+The new text.
diff --git a/specs/Added.md b/specs/Added.md
new file mode 100644
index 0000000..3333333
--- /dev/null
+++ b/specs/Added.md
@@ -0,0 +1,1 @@
+A new spec.
diff --git a/specs/Deleted.md b/specs/Deleted.md
deleted file mode 100644
index 4444444..0000000
--- a/specs/Deleted.md
+++ /dev/null
@@ -1,1 +0,0 @@
-A spec no longer kept.
diff --git a/src/relay/queue.py b/src/relay/queue.py
index 5555555..6666666 100644
--- a/src/relay/queue.py
+++ b/src/relay/queue.py
@@ -1,1 +1,1 @@
-LIMIT = 512
+LIMIT = 256
"""
      let scripted = newScriptedActionSource("invented change: files moved")
      scripted.addDiff(RelaySessionId, SinceMain, parseUnifiedDiff(moved),
                       snapshot = RelayHeadSnapshot)
      let source = newStandInDataSource(standInSourceParams(
        label = scripted.label, over = scripted, holding = {slFileContent}))
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check source.wholeFileReads == @[
        "specs/New-Name.md@" & RelayHeadSnapshot.id,
        "specs/Added.md@" & RelayHeadSnapshot.id]
      # A diff that names its snapshot by content id only is read at it.
      let byContent = newScriptedActionSource("invented change: content id")
      byContent.addDiff(RelaySessionId, SinceMain, parseUnifiedDiff(moved),
                        snapshot = SnapshotRef(contentId: RelayHeadSnapshot.contentId))
      let byContentSource = newStandInDataSource(standInSourceParams(
        label = byContent.label, over = byContent, holding = {slFileContent}))
      let other = newChangesVM(byContentSource, relayScope())
      other.load()
      check byContentSource.wholeFileReads == @[
        "specs/New-Name.md@" & RelayHeadSnapshot.contentId,
        "specs/Added.md@" & RelayHeadSnapshot.contentId]
      vm.dispose()
      other.dispose()
      disposeRoot()

  test "a diff that names no snapshot asks no read, and its spec files fall back":
    createRoot proc(disposeRoot: proc()) =
      # The diff does not say which files its hunks count in, so the head
      # is not read in their place: no read is asked at all.
      let scripted = newScriptedActionSource("invented change: no snapshot")
      scripted.addDiff(RelaySessionId, SinceMain, relayChange())
      let source = newStandInDataSource(standInSourceParams(
        label = scripted.label, over = scripted, holding = {slFileContent}))
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check source.heldFileContents.len == 0
      check vm.state.val == asReady
      check vm.cardLine[0 .. 2] == fallback
      vm.dispose()
      disposeRoot()

  test "a base changed while the reads are out never draws the fallback":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      # Every ready drawing, with the base it was drawn for (read untracked:
      # a base selected is drawn once its diff answers, not when it is set).
      var drawn: seq[(string, seq[string])]
      createEffect proc() =
        if vm.state.val == asReady:
          drawn.add (untrack(proc(): string = vm.base.val), vm.cardLine)
      vm.load()
      check source.heldFileContents.len == 2
      vm.selectBase("session")
      check vm.state.val == asReady
      vm.selectBase(MergeBase)
      check vm.state.val == asLoading
      source.heldFileContents.releaseFrom(2)
      check vm.state.val == asReady
      check vm.cardLine[0 .. 2] == named
      # The session's own diff changes no spec file: its drawing is the
      # record's five entries. The merge base's is all its named cards.
      check drawn.len > 0
      for (base, lines) in drawn:
        if base == MergeBase:
          check lines.len == 8 and lines[0 .. 2] == named
        else:
          check lines.len == 5
          for line in lines: check line.startsWith("specs | ")
      vm.dispose()
      disposeRoot()

  test "a reload never reads ready before its answers":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      var drawn: seq[seq[string]]
      createEffect proc() =
        if vm.state.val == asReady: drawn.add vm.cardLine
      vm.load()
      check vm.state.val == asLoading             # the spec reads are out
      vm.load()                                   # a plain reload
      check vm.state.val == asLoading
      check drawn.len == 0
      source.heldFileContents.releaseFrom(2)
      check vm.state.val == asReady
      # A reload and a restart of a ready panel, every read answering.
      source.holding.excl slFileContent
      vm.load()
      vm.restart()
      check vm.state.val == asReady
      check drawn.len > 0
      for lines in drawn: check lines.len == 8 and lines[0 .. 2] == named
      vm.dispose()
      disposeRoot()

  test "a restart while the reads are out waits for its own":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      # What a view draws: the loading notice until the panel is ready,
      # then the cards. A restart must not read ready before its own reads
      # answer, so the only cards ever drawn are the named ones.
      var drawn: seq[seq[string]]
      createEffect proc() =
        if vm.state.val == asReady: drawn.add vm.cardLine
      vm.load()
      source.heldFileContents.release(0)      # one read answered, one out
      vm.restart()
      check source.heldFileContents.len == 4
      check vm.state.val == asLoading
      let revision = vm.revision.val
      source.heldFileContents.release(1)      # the replaced answer's
      check vm.revision.val == revision
      check vm.state.val == asLoading
      source.heldFileContents.releaseFrom(2)
      check vm.state.val == asReady
      check vm.cardLine[0 .. 2] == named
      check drawn.len > 0
      for lines in drawn: check lines.len == 8 and lines[0 .. 2] == named
      vm.dispose()
      disposeRoot()

  test "a read answered twice counts once":
    createRoot proc(disposeRoot: proc()) =
      let source = heldChanges()
      source.holding.incl slFileContent
      let vm = newChangesVM(source, relayScope())
      vm.load()
      source.heldFileContents.release(0)
      source.heldFileContents.release(0)      # the same read, answered again
      check vm.state.val == asLoading
      source.heldFileContents.release(1)
      check vm.state.val == asReady
      check vm.cardLine[0 .. 2] == named
      vm.dispose()
      disposeRoot()

  test "a deleted spec file is not read; its removed lines name its card":
    createRoot proc(disposeRoot: proc()) =
      const gone = """diff --git a/specs/Gone.md b/specs/Gone.md
deleted file mode 100644
index 4444444..0000000
--- a/specs/Gone.md
+++ /dev/null
@@ -1,3 +0,0 @@
-# Gone
-### G-REQ1 Kept no more
-The text.
"""
      let source = standInOver(parseUnifiedDiff(gone))
      let vm = newChangesVM(source, relayScope())
      vm.load()
      check source.heldFileContents.len == 0
      check vm.state.val == asReady
      check vm.cardLine[0] == "requirements | G-REQ1 Kept no more | removed [quiet]"
      vm.dispose()
      disposeRoot()

  test "a spec file changed both committed and uncommitted is not rebuilt before the change":
    createRoot proc(disposeRoot: proc()) =
      # Its hunks count in two files (the base and the commit, the commit
      # and the working tree), so no file before the change is rebuilt from
      # them: the committed lines fall back, the working tree's are read.
      const committed = """diff --git a/specs/Joined.md b/specs/Joined.md
index 1111111..2222222 100644
--- a/specs/Joined.md
+++ b/specs/Joined.md
@@ -3,1 +3,1 @@
-First old.
+First new.
"""
      const uncommitted = """diff --git a/specs/Joined.md b/specs/Joined.md
index 2222222..3333333 100644
--- a/specs/Joined.md
+++ b/specs/Joined.md
@@ -5,1 +5,1 @@
-Second old.
+Second new.
"""
      let source = standInOver(mergeBaseRelative(parseUnifiedDiff(committed),
        parseUnifiedDiff(uncommitted, coUncommitted)),
        @[("specs/Joined.md",
           "# J\n### J-REQ1 First\nFirst new.\n### J-REQ2 Second\nSecond new.\n")])
      let vm = newChangesVM(source, relayScope())
      vm.load()
      source.heldFileContents.releaseFrom()
      check vm.state.val == asReady
      check vm.cardLine[0 .. 1] == @[
        "requirements | specs/Joined.md | modified [quiet]",
        "requirements | J-REQ2 Second | modified [quiet]"]
      vm.dispose()
      disposeRoot()

  test "a spec file with two hunks, the second a pure insertion, is rebuilt and named":
    createRoot proc(disposeRoot: proc()) =
      const two = """diff --git a/specs/Two.md b/specs/Two.md
index 1111111..2222222 100644
--- a/specs/Two.md
+++ b/specs/Two.md
@@ -3,1 +3,1 @@
-One old.
+One new.
@@ -5,0 +6,1 @@
+Two added.
"""
      let source = standInOver(parseUnifiedDiff(two), @[("specs/Two.md",
        "# T\n### T-REQ1 One\nOne new.\n### T-REQ2 Two\nTwo.\nTwo added.\n")])
      let vm = newChangesVM(source, relayScope())
      vm.load()
      source.heldFileContents.releaseFrom()
      check vm.state.val == asReady
      check vm.cardLine[0 .. 1] == @[
        "requirements | T-REQ1 One | modified [quiet]",
        "requirements | T-REQ2 Two | modified [quiet]"]
      vm.dispose()
      disposeRoot()

  test "a hunk whose header does not start where its lines do gives that file the fallback":
    createRoot proc(disposeRoot: proc()) =
      # A removal with no context: its old side starts at line 3, its new
      # side says after line 3 of the file read, which is one line further
      # on. Placed by its old numbers alone, it would sit under T-REQ1.
      const drift = """diff --git a/specs/Drift.md b/specs/Drift.md
index 1111111..2222222 100644
--- a/specs/Drift.md
+++ b/specs/Drift.md
@@ -3,1 +3,0 @@
-Text one.
"""
      let source = standInOver(parseUnifiedDiff(drift), @[("specs/Drift.md",
        "# Spec\n### T-REQ1 One\n### T-REQ2 Two\nText two.\n")])
      let vm = newChangesVM(source, relayScope())
      vm.load()
      source.heldFileContents.releaseFrom()
      check vm.state.val == asReady
      check vm.cardLine[0] == "requirements | specs/Drift.md | modified [quiet]"
      vm.dispose()
      disposeRoot()

# ---------------------------------------------------------------------------
# CTF-P4 step 7a: the Tests tab's runs per platform (the P4 study's W rows,
# §5.5; R21-R24, B22-B25)
# ---------------------------------------------------------------------------

let depthEntry = "RB-M2:test_depth_metric_reports_each_queue"
let slowEntry = "RB-M2:test_slow_station_is_told_to_slow_down"
let boundEntry = "RB-M1:test_queue_bound_holds"
let runbookEntry = "RB-M3:test_runbook_links_resolve"
let depthTest = relayTestId("test_depth_metric_reports_each_queue")
let boundTest = relayTestId("test_queue_bound_holds")
let LinuxKey = platformKey(LinuxX86)
let MacKey = platformKey(MacArm)
let WindowsKey = platformKey(WindowsX86)
let LinuxArmKey = platformKey(LinuxArm)

const OtherFamilies = ["test_runs_vm", "trace_opener_vm"]
  ## The viewmodels `ChangesVM` may not import (the P4 study's R23, P3 D17).

proc otherFamilyImports(text: string): seq[string] =
  ## The other families' modules that `text`'s top-level `import` and
  ## `from` statements name, once each, in order: a statement is read with
  ## its bracketed continuation lines, and a module counts by its file name
  ## (`./test_runs_vm`, `./[a, test_runs_vm]`, `from ./test_runs_vm import …`).
  var statement = ""
  var depth = 0
  proc scan(stmt: string; found: var seq[string]) =
    for name in OtherFamilies:
      var at = stmt.find(name)
      while at >= 0:
        let before = if at == 0: ' ' else: stmt[at - 1]
        let after = if at + name.len >= stmt.len: ' ' else: stmt[at + name.len]
        if before notin IdentChars and after notin IdentChars:
          if name notin found: found.add name
          break
        at = stmt.find(name, at + 1)
  for line in text.splitLines:
    if depth == 0 and (line.startsWith("import ") or line.startsWith("from ")):
      statement = line
    elif depth > 0:
      statement.add " " & line
    else: continue
    depth += line.count('[') - line.count(']')
    if depth <= 0:
      depth = 0
      scan(statement, result)
      statement = ""

proc tabOver(fixture: string): ChangesVM =
  ## The Tests tab of a W story's source, loaded, the Tests tab shown.
  result = newChangesVM(changesTestsFixture(fixture), testRunsScope())
  result.load()
  result.selectTab(rtTests)

proc standInTab(fixture: string; load: StandInLoad; reason: string): ChangesVM =
  ## The Tests tab of a W story's source behind the stand-in source, with
  ## the test-run read `load` failing with `reason` (every other read is the
  ## scripted source's), loaded, the Tests tab shown.
  let scripted = changesTestsFixture(fixture)
  let source = newStandInDataSource(standInSourceParams(label = scripted.label, over = scripted))
  source.failLoad(load, reason)
  result = newChangesVM(source, testRunsScope())
  result.load()
  result.selectTab(rtTests)

proc scripted(vm: ChangesVM): ScriptedTestRunSource =
  ScriptedTestRunSource(vm.feed.source)

const FailedCatalogError = "the test catalog could not be read: answered 503"

proc recordedTabFailing(platform: string): ChangesVM =
  ## The Tests tab of `tests-recorded` (a trace recorded on Linux x86-64)
  ## with the catalog read of the platform key `platform` failing, and every
  ## start held as sent.
  let source = changesTestsFixture("tests-recorded")
  source.catalogErrors.add (platform, FailedCatalogError)
  source.script.setRule(oaStartTestRun, neverAnswered())
  result = newChangesVM(source, testRunsScope())
  result.load()
  result.selectTab(rtTests)

proc entries(vm: ChangesVM): seq[string] =
  for g in vm.tests:
    for e in g.entries: result.add entryKey(e)

proc cellLine(vm: ChangesVM; key: string): seq[string] =
  ## `<platform label> <status word>` per offered platform.
  for c in vm.testCells(key): result.add c.label & " " & c.statusWord

suite "the Tests tab's runs per platform":
  test "W1, W3: a joined entry has one cell per offered platform; one the catalog does not know has none":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      check vm.entries == @[depthEntry, slowEntry, boundEntry,
                            "RB-M1:test_oldest_frame_is_shed", runbookEntry]
      check vm.cellLine(depthEntry) == @["Linux x86-64 failed", "Linux arm64 not run",
                                         "macOS arm64 passed", "Windows x86-64 failed"]
      check vm.cellLine(boundEntry) == @["Linux x86-64 passed", "Linux arm64 not run",
                                         "macOS arm64 passed", "Windows x86-64 passed"]
      check vm.entryTest(depthEntry).testId == depthTest
      # W3: not in the catalog -- no marks, no Run or Record, the reason.
      let runbook = vm.entryTest(runbookEntry)
      check runbook.testId == ""
      check runbook.reason.len > 0
      check vm.testCells(runbookEntry).len == 0
      check not vm.toggleEntry(runbookEntry)
      check not vm.isOpen(runbookEntry)
      check vm.testsNotice == ""
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_tests_agree (R21): the tab and the Tests panel, over one feed and one tracker, read every cell alike":
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-recorded")
      let tracker = newActionTracker()
      let feed = newTestRunFeed(source, testRunsScope(), tracker)
      let tab = newChangesVM(source, testRunsScope(), tracker = tracker, feed = feed)
      let panel = newTestRunsVM(source, testRunsScope(), tracker = tracker, feed = feed)
      tab.load()
      check feed.state.val == asReady
      var compared = 0
      for key in tab.entries:
        let testId = tab.entryTest(key).testId
        if testId.len == 0: continue
        let cells = tab.testCells(key)
        check cells.len == 4
        for c in cells:
          check c.statusWord == statusWord(feed.cellOf(testId, c.platform).status)
          check tab.canRun(key, c.platform) == panel.canRun(testId, c.platform)
          check tab.runAbsence(key, c.platform) == panel.runAbsence(testId, c.platform)
          check tab.canRecord(key, c.platform) == panel.canRecord(testId, c.platform)
          check tab.recordAbsence(key, c.platform) == panel.recordAbsence(testId, c.platform)
          check tab.openMode(key, c.platform) == panel.openMode(testId, c.platform)
          check tab.openTitle(key, c.platform) == panel.openTitle(testId, c.platform)
          check c.runAbsence == panel.runAbsence(testId, c.platform)
          check c.recordAbsence == panel.recordAbsence(testId, c.platform)
          inc compared
      check compared == 16
      # A press in one is `Sending…` in the other, then `running` in both.
      source.script.setRule(oaStartTestRun, neverAnswered())
      check panel.run(RunScope(kind: scCell, testId: boundTest, platform: LinuxKey))
      check tab.runAbsence(boundEntry, LinuxKey) == SendingText
      check not tab.canRun(boundEntry, LinuxKey)
      check tab.recordAbsence(boundEntry, LinuxKey) == RecordWaitsForRunText
      check tab.canRun(boundEntry, MacKey)
      tab.dispose()
      panel.dispose()
      feed.close()
      disposeRoot()

  test "a press in the tab is Sending… in the panel, then each moves as the run's events arrive":
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-platforms")
      let tracker = newActionTracker()
      let feed = newTestRunFeed(source, testRunsScope(), tracker)
      let tab = newChangesVM(source, testRunsScope(), tracker = tracker, feed = feed)
      let panel = newTestRunsVM(source, testRunsScope(), tracker = tracker, feed = feed)
      tab.load()
      source.script.setRule(oaStartTestRun, neverAnswered())
      check tab.runTest(boundEntry, MacKey)
      check panel.runAbsence(boundTest, MacKey) == SendingText
      check tab.runAbsence(boundEntry, MacKey) == SendingText
      tab.dispose()
      panel.dispose()
      feed.close()
      disposeRoot()
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-platforms")
      let tracker = newActionTracker()
      let feed = newTestRunFeed(source, testRunsScope(), tracker)
      let tab = newChangesVM(source, testRunsScope(), tracker = tracker, feed = feed)
      let panel = newTestRunsVM(source, testRunsScope(), tracker = tracker, feed = feed)
      tab.load()
      source.startScript = @[
        runStartedEvent("", MacArm, "ah-executors", "pytest"),
        testStartedEvent("", MacArm, boundTest),
        testFinishedEvent("", MacArm, boundTest, "failed", 31),
        runFinishedEvent("", MacArm)]
      check tab.runTest(boundEntry, MacKey)
      check source.playNext() and source.playNext()
      check statusWord(feed.cellOf(boundTest, MacKey).status) == "running"
      var mac = ""
      for c in tab.testCells(boundEntry):
        if c.platform == MacKey: mac = c.statusWord
      check mac == "running"
      check tab.runAbsence(boundEntry, MacKey) == RunInProgressOnPlatformText
      check panel.runAbsence(boundTest, MacKey) == RunInProgressOnPlatformText
      source.playAll()
      for c in tab.testCells(boundEntry):
        if c.platform == MacKey: mac = c.statusWord
      check mac == "failed"
      check tab.canRun(boundEntry, MacKey)
      tab.dispose()
      panel.dispose()
      feed.close()
      disposeRoot()

  test "test_changes_vm_tests_requests (R22): Run and Record send one start for one test on one platform, only to the scripted seam":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      let source = vm.scripted
      source.script.setRule(oaStartTestRun, neverAnswered())
      check vm.runTest(boundEntry, LinuxKey)
      check vm.recordTest(depthEntry, MacKey)
      check source.record.len == 2
      check source.record[0].startsWith($oaStartTestRun)
      check "choices=" & boundTest in source.record[0]
      check source.record[0].count("platform=") == 1
      check "platform=" & LinuxKey in source.record[0]
      check "record=none" in source.record[0] and "reuse=certified" in source.record[0]
      check "choices=" & depthTest in source.record[1]
      check source.record[1].count("platform=") == 1
      check "platform=" & MacKey in source.record[1]
      check "record=all" in source.record[1] and "reuse=never" in source.record[1]
      # The panel's settings and its Cancel are not the tab's.
      check not compiles(vm.cancel())
      check not compiles(vm.setPlatform(LinuxKey, false))
      check not compiles(vm.setRecordMode(rmAll))
      check not compiles(vm.setReuse(false))
      # Nothing it cannot press is sent: an entry the catalog does not know,
      # a platform whose catalog lacks the test, a platform it cannot record on.
      check not vm.runTest(runbookEntry, LinuxKey)
      check not vm.recordTest(boundEntry, WindowsKey)
      check source.record.len == 2
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_tests_tracker (B23): a tracker passed in is the tab's and its feed's":
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-platforms")
      let tracker = newActionTracker()
      let vm = newChangesVM(source, testRunsScope(), tracker = tracker)
      check vm.tracker == tracker
      check vm.feed.tracker == tracker
      let feed = newTestRunFeed(source, testRunsScope(), tracker)
      let withFeed = newChangesVM(source, testRunsScope(), feed = feed)
      check withFeed.feed == feed
      check withFeed.tracker == tracker
      vm.dispose()
      withFeed.dispose()
      feed.close()
      disposeRoot()

  test "test_changes_vm_family_imports (R23): changes_vm.nim imports neither the Tests panel's viewmodel nor the trace opener's":
    # Read when the test is compiled, so the JS build checks the same text.
    const text = staticRead(currentSourcePath().parentDir / ".." / "src" /
                            "nim_agents_isonim_viewmodels" / "agent_harbor" / "changes_vm.nim")
    check otherFamilyImports(text).len == 0
    # A planted import is reported, in each spelling.
    check otherFamilyImports(text & "\nimport ./test_runs_vm\n") == @["test_runs_vm"]
    check otherFamilyImports(text & "\nimport ./[action_tracker, trace_opener_vm]\n") ==
      @["trace_opener_vm"]
    check otherFamilyImports(text & "\nfrom ./test_runs_vm import TestRunsVM\n") ==
      @["test_runs_vm"]

  test "W4, W11 (R24): the keyboard walks the entries and an opened entry's sub-rows; Enter on a sub-row presses its open control":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-recorded")
      check vm.focusables == @[depthEntry, slowEntry, boundEntry,
                               "RB-M1:test_oldest_frame_is_shed", runbookEntry]
      check vm.focusNext()
      check vm.focus.val == depthEntry
      check vm.toggleFocused()
      check vm.isOpen(depthEntry)
      check vm.focusables == @[depthEntry,
                               depthEntry & "@" & LinuxKey, depthEntry & "@" & LinuxArmKey,
                               depthEntry & "@" & MacKey, depthEntry & "@" & WindowsKey,
                               slowEntry, boundEntry, "RB-M1:test_oldest_frame_is_shed",
                               runbookEntry]
      check vm.focusNext()
      check vm.focus.val == depthEntry & "@" & LinuxKey
      # The recorded trace opens: the host is asked, nothing is sent.
      check vm.openMode(depthEntry, LinuxKey).kind == omOpenExisting
      check vm.toggleFocused()
      check vm.traceRequests.val == 1
      check vm.requestedTrace.val.reference.id == OneTraceId
      check vm.requestedTrace.val.testId == depthTest
      check vm.requestedTrace.val.platform == LinuxKey
      check vm.scripted.record.len == 0
      # Enter on the entry closes it, and its sub-rows leave the keyboard's path.
      check vm.focusPrevious()
      check vm.toggleFocused()
      check not vm.isOpen(depthEntry)
      check vm.focusables.len == 5
      # The entry the catalog does not know does not open.
      vm.focus.val = runbookEntry
      check not vm.toggleFocused()
      vm.dispose()
      disposeRoot()

  test "W11: r, R and Ctrl+Enter on a sub-row; on an entry they do nothing":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      let source = vm.scripted
      source.script.setRule(oaStartTestRun, neverAnswered())
      vm.focus.val = boundEntry
      check not vm.runFocused()
      check not vm.recordFocused()
      check vm.toggleEntry(boundEntry)
      vm.focus.val = boundEntry & "@" & MacKey
      check vm.runFocused()
      check "platform=" & MacKey in source.record[0] and "record=none" in source.record[0]
      vm.focus.val = boundEntry & "@" & LinuxKey
      check vm.recordFocused()
      check "platform=" & LinuxKey in source.record[1] and "record=all" in source.record[1]
      vm.dispose()
      disposeRoot()

  test "W6: with nothing recorded the open control records, then opens the trace once it is created":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      let source = vm.scripted
      source.startScript = @[
        runStartedEvent("", LinuxX86, "reprobuild", "pytest"),
        testStartedEvent("", LinuxX86, boundTest),
        testFinishedEvent("", LinuxX86, boundTest, "passed", 20),
        traceStartedEvent("", LinuxX86, boundTest, "ct-pytest"),
        traceCreatedEvent("", LinuxX86, boundTest, SecondTraceId),
        runFinishedEvent("", LinuxX86)]
      check vm.openMode(boundEntry, LinuxKey).kind == omRecordAndOpen
      check vm.openTitle(boundEntry, LinuxKey).startsWith("Record, then open the trace. ")
      check vm.openTrace(boundEntry, LinuxKey)
      check source.record.len == 1
      check "record=all" in source.record[0] and "reuse=never" in source.record[0]
      check vm.waitingToOpen == 1
      check vm.traceRequests.val == 0
      for _ in 1 .. 4: check source.playNext()
      check vm.traceRequests.val == 0
      check source.playNext()   # trace-created
      check vm.traceRequests.val == 1
      check vm.requestedTrace.val.reference.id == SecondTraceId
      check vm.waitingToOpen == 0
      source.playAll()
      check vm.traceRequests.val == 1
      check vm.openMode(boundEntry, LinuxKey).kind == omOpenExisting
      vm.dispose()
      disposeRoot()

  test "W7: Record disabled with the panel's reason; a recording not kept shows no open control":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-recorded")
      check not vm.canRecord(boundEntry, WindowsKey)
      check vm.recordAbsence(boundEntry, WindowsKey) == WindowsRecordReason
      var linux: ChangesTestCell
      for c in vm.testCells(boundEntry):
        if c.platform == LinuxKey: linux = c
      check linux.cell.recording == recDiscarded
      check linux.recordingWord == RecordingDiscardedText
      vm.dispose()
      disposeRoot()

  test "W5: a running cell says where to cancel it; the tab has no Cancel":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-running")
      # The run in progress: the depth metric started on Linux x86-64, the
      # bound test already passed there.
      var running, passed: ChangesTestCell
      for c in vm.testCells(depthEntry):
        if c.platform == LinuxKey: running = c
      for c in vm.testCells(boundEntry):
        if c.platform == LinuxKey: passed = c
      check running.cell.status == tsRunning
      check running.cancelTitle == CancelInTestsPanelText
      check passed.statusWord == "passed"
      check passed.cancelTitle == ""
      vm.dispose()
      disposeRoot()

  test "W8: a refused press says why on its sub-row; the cell is unchanged":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-refused")
      check vm.toggleEntry(boundEntry)
      let before = vm.cellLine(boundEntry)
      check vm.runTest(boundEntry, LinuxKey)
      check vm.refusalOf(boundEntry, LinuxKey) == NotStartedPrefix & UnpushedReason
      check vm.refusalOf(boundEntry, MacKey) == ""
      check vm.cellLine(boundEntry) == before
      # The next press on that sub-row clears it.
      vm.scripted.script.setRule(oaStartTestRun, neverAnswered())
      check vm.runTest(boundEntry, LinuxKey)
      check vm.refusalOf(boundEntry, LinuxKey) == ""
      vm.dispose()
      disposeRoot()

  test "W10: test-run data that cannot be read leaves P3's tab readable, says so once, and Retry reads again":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-runs-failing")
      check vm.state.val == asReady
      check vm.entries.len == 5
      check vm.testsNotice == TestRunsUnavailablePrefix & ChangesTestsRunsError
      check vm.testCells(boundEntry).len == 0
      check not vm.toggleEntry(boundEntry)
      check vm.focusables == @[depthEntry, slowEntry, boundEntry,
                               "RB-M1:test_oldest_frame_is_shed", runbookEntry]
      vm.scripted.testRunsError = ""
      vm.scripted.runs = @[finishedRun()]
      vm.retryTestRuns()
      check vm.testsNotice == ""
      check vm.testCells(boundEntry).len == 4
      vm.dispose()
      disposeRoot()

  test "W10, W7: one platform's failed catalog read is that platform's; the others draw as usual":
    createRoot proc(disposeRoot: proc()) =
      const CatalogError = "the test catalog could not be read: answered 503"
      let source = changesTestsFixture("tests-platforms")
      source.catalogErrors.add (WindowsKey, CatalogError)
      let vm = newChangesVM(source, testRunsScope())
      vm.load()
      vm.selectTab(rtTests)
      let unavailable = TestRunsUnavailablePrefix & "Windows x86-64: " & CatalogError
      check vm.state.val == asReady
      check vm.testsNotice == unavailable
      # The feed keeps the failure as that platform's: failed, with the reason.
      check vm.feed.catalogOf(WindowsKey).catalog.state == csFailed
      check vm.feed.catalogOf(WindowsKey).catalog.reason == CatalogError
      check not vm.feed.catalogOf(WindowsKey).missing
      # The other platforms draw as usual; only the failed one's cell is
      # unavailable, and every control on it says why.
      check vm.cellLine(boundEntry) == @["Linux x86-64 passed", "Linux arm64 not run",
                                         "macOS arm64 passed", "Windows x86-64 passed"]
      for c in vm.testCells(boundEntry):
        if c.platform == WindowsKey:
          check c.unavailable == unavailable
          check c.runAbsence == unavailable
          check c.recordAbsence == unavailable
          check c.open.absence == unavailable
        else:
          check c.unavailable == ""
      check vm.canRun(boundEntry, LinuxKey)
      check vm.runAbsence(boundEntry, WindowsKey) == unavailable
      check vm.toggleEntry(boundEntry)
      check vm.isOpen(boundEntry)
      # The other catalogs name the test: the link selects it.
      check vm.testsLink(boundEntry) == selectTestRequest(boundTest)
      # Retry once the catalog reads.
      source.catalogErrors = @[]
      vm.retryTestRuns()
      check vm.testsNotice == ""
      check vm.runAbsence(boundEntry, WindowsKey) == ""
      vm.dispose()
      disposeRoot()

  test "W7: a platform the source holds no catalog for is not a failed read; it keeps its own reason":
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-platforms")
      # An offered platform no backend serves, with no catalog at the source
      # (its catalog read answers `missing`).
      source.offers.add PlatformOffer(platform: testPlatform(WindowsArm))
      let armKey = platformKey(WindowsArm)
      let vm = newChangesVM(source, testRunsScope())
      vm.load()
      vm.selectTab(rtTests)
      check vm.testsNotice == ""
      check vm.feed.catalogOf(armKey).missing
      check vm.feed.catalogOf(armKey).missingReason.len > 0
      # Not a failed read: no error, and the catalog is not failed.
      check vm.feed.catalogOf(armKey).error == ""
      check vm.feed.catalogOf(armKey).catalog.state != csFailed
      check vm.cellLine(boundEntry) == @["Linux x86-64 passed", "Linux arm64 not run",
                                         "macOS arm64 passed", "Windows x86-64 passed",
                                         "Windows arm64 not run"]
      for c in vm.testCells(boundEntry):
        check c.unavailable == ""
        if c.platform == armKey:
          check c.runAbsence == "No backend serves arch.aarch64 os.windows"
      check vm.canRun(boundEntry, LinuxKey)
      vm.dispose()
      disposeRoot()

  test "W10: every platform's catalog read failed: one notice naming each platform's reason":
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-platforms")
      # Each platform fails with its own reason, named after the platform,
      # so the check below does not depend on the offer's order.
      for o in source.offers:
        source.catalogErrors.add (platformKey(o.platform),
                                  "answered 503 for " & platformKey(o.platform))
      let vm = newChangesVM(source, testRunsScope())
      vm.load()
      vm.selectTab(rtTests)
      check source.offers.len == 4
      let notice = vm.testsNotice
      check notice.startsWith(TestRunsUnavailablePrefix)
      let reasons = notice[TestRunsUnavailablePrefix.len .. ^1].split("; ")
      check reasons.len == source.offers.len
      for o in source.offers:
        let key = platformKey(o.platform)
        check vm.feed.platformLabelOf(key) & ": answered 503 for " & key in reasons
      # No catalog names the test: no cells, every reason is the notice
      # (not that the catalog names no such test), and the link shows the
      # panel with nothing selected.
      check vm.testCells(depthEntry).len == 0
      check vm.runAbsence(depthEntry, LinuxKey) == vm.testsNotice
      check not vm.toggleEntry(depthEntry)
      check vm.testsLink(depthEntry) == showTestsPanelRequest()
      vm.dispose()
      # A failed runs read alone still draws the notice (unchanged).
      let noRuns = standInTab("tests-platforms", slSessionTestRuns,
                              "the test runs could not be read: answered 503")
      check noRuns.testsNotice == TestRunsUnavailablePrefix &
        "the test runs could not be read: answered 503"
      noRuns.dispose()
      disposeRoot()

  test "W10, W6: on a platform whose catalog read failed, Enter opens the recorded trace; the control is drawn available":
    createRoot proc(disposeRoot: proc()) =
      let vm = recordedTabFailing(LinuxKey)
      let unavailable = TestRunsUnavailablePrefix & "Linux x86-64: " & FailedCatalogError
      check vm.testsNotice == unavailable
      var linux: ChangesTestCell
      for c in vm.testCells(depthEntry):
        if c.platform == LinuxKey: linux = c
      check linux.unavailable == unavailable
      # Opening a trace already recorded needs no catalog: available, with
      # its usual title, and the tab's reads say the same as the cell.
      check linux.open.kind == omOpenExisting
      check linux.open.absence == ""
      check linux.openTitle.len > 0
      check linux.openTitle != unavailable
      check vm.openMode(depthEntry, LinuxKey) == linux.open
      check vm.openTitle(depthEntry, LinuxKey) == linux.openTitle
      # Enter on the sub-row, and Ctrl+Enter, open it; nothing is sent.
      check vm.toggleEntry(depthEntry)
      vm.focus.val = depthEntry & "@" & LinuxKey
      check vm.toggleFocused()
      check vm.traceRequests.val == 1
      check vm.requestedTrace.val.reference.id == OneTraceId
      check vm.requestedTrace.val.platform == LinuxKey
      check vm.openFocused(redirected = true)
      check vm.traceRequests.val == 2
      check vm.scripted.record.len == 0
      vm.dispose()
      disposeRoot()

  test "W10: on that platform Run, Record and an open control that records refuse with W10's reason and send nothing":
    createRoot proc(disposeRoot: proc()) =
      let vm = recordedTabFailing(LinuxKey)
      let unavailable = TestRunsUnavailablePrefix & "Linux x86-64: " & FailedCatalogError
      check vm.runAbsence(depthEntry, LinuxKey) == unavailable
      check vm.recordAbsence(depthEntry, LinuxKey) == unavailable
      check not vm.runTest(depthEntry, LinuxKey)
      check not vm.recordTest(depthEntry, LinuxKey)
      check vm.toggleEntry(depthEntry)
      vm.focus.val = depthEntry & "@" & LinuxKey
      check not vm.runFocused()
      check not vm.recordFocused()
      # With Shift the open control would record again: W10's reason.
      vm.shiftHeld.val = true
      check vm.openMode(depthEntry, LinuxKey).kind == omRefreshAndOpen
      check vm.openMode(depthEntry, LinuxKey).absence == unavailable
      check vm.openTitle(depthEntry, LinuxKey) == unavailable
      check not vm.toggleFocused()
      check not vm.openTrace(depthEntry, LinuxKey)
      check vm.scripted.record.len == 0
      check vm.traceRequests.val == 0
      check vm.waitingToOpen == 0
      # Another platform's Run still sends. This relies on the fixture having
      # no active run on macOS arm64 (its only run there has finished), so no
      # run in progress blocks the start.
      vm.shiftHeld.val = false
      check vm.runTest(depthEntry, MacKey)
      check vm.scripted.record.len == 1
      vm.dispose()
      disposeRoot()

  test "W10: with one catalog read failed, each control on every platform acts exactly when its cell draws it available":
    createRoot proc(disposeRoot: proc()) =
      # The fixture's offered platforms, read from its source: the cells are
      # one per offered platform, in the offer's order.
      var platforms: seq[string]
      for o in changesTestsFixture("tests-recorded").offers:
        platforms.add platformKey(o.platform)
      check platforms.len == 4
      for platform in platforms:
        for control in ["run", "record", "open", "open with Shift"]:
          # A tab of its own per press, so one press cannot block another.
          let vm = recordedTabFailing(LinuxKey)
          vm.shiftHeld.val = control == "open with Shift"
          var cell: ChangesTestCell
          for c in vm.testCells(depthEntry):
            if c.platform == platform: cell = c
          let drawn =
            case control
            of "run": cell.runAbsence.len == 0
            of "record": cell.recordAbsence.len == 0
            else: cell.open.absence.len == 0
          let acted =
            case control
            of "run": vm.runTest(depthEntry, platform)
            of "record": vm.recordTest(depthEntry, platform)
            else: vm.openTrace(depthEntry, platform)
          checkpoint(platform & ": " & control)
          check acted == drawn
          check (vm.scripted.record.len + vm.traceRequests.val > 0) == acted
          vm.dispose()
      disposeRoot()

  test "W10, W3: while one catalog read has failed, an entry no answered catalog names gives the notice, not that no catalog names it":
    createRoot proc(disposeRoot: proc()) =
      let vm = recordedTabFailing(WindowsKey)
      let notice = TestRunsUnavailablePrefix & "Windows x86-64: " & FailedCatalogError
      check vm.testsNotice == notice
      # No catalog that answered names the runbook entry, and the failed one
      # might: its reason is the notice, never the join's sentence.
      let joined = vm.entryTest(runbookEntry)
      check joined.testId == ""
      check joined.reason.len > 0
      check vm.runAbsence(runbookEntry, LinuxKey) == notice
      check vm.recordAbsence(runbookEntry, LinuxKey) == notice
      check vm.openTitle(runbookEntry, LinuxKey) == notice
      check vm.openMode(runbookEntry, LinuxKey).absence == notice
      check vm.runAbsence(runbookEntry, LinuxKey) != joined.reason
      check vm.testCells(runbookEntry).len == 0
      check not vm.toggleEntry(runbookEntry)
      check vm.testsLink(runbookEntry) == showTestsPanelRequest()
      # Once every catalog reads, the entry is W3 again, with the join's reason.
      vm.scripted.catalogErrors = @[]
      vm.retryTestRuns()
      check vm.testsNotice == ""
      check vm.runAbsence(runbookEntry, LinuxKey) == vm.entryTest(runbookEntry).reason
      vm.dispose()
      disposeRoot()

  test "test_changes_vm_tests_agree (R21), W10: on a platform whose catalog read failed, the tab and the Tests panel allow the same presses":
    createRoot proc(disposeRoot: proc()) =
      let source = changesTestsFixture("tests-recorded")
      source.catalogErrors.add (LinuxKey, FailedCatalogError)
      let tracker = newActionTracker()
      let feed = newTestRunFeed(source, testRunsScope(), tracker)
      let tab = newChangesVM(source, testRunsScope(), tracker = tracker, feed = feed)
      let panel = newTestRunsVM(source, testRunsScope(), tracker = tracker, feed = feed)
      tab.load()
      check feed.state.val == asReady
      let unavailable = TestRunsUnavailablePrefix & "Linux x86-64: " & FailedCatalogError
      var compared, onFailed = 0
      for key in tab.entries:
        let testId = tab.entryTest(key).testId
        if testId.len == 0: continue
        for c in tab.testCells(key):
          checkpoint(key & " on " & c.platform)
          # The same presses, and the same open mode.
          check tab.canRun(key, c.platform) == panel.canRun(testId, c.platform)
          check tab.canRecord(key, c.platform) == panel.canRecord(testId, c.platform)
          let tabOpen = tab.openMode(key, c.platform)
          let panelOpen = panel.openMode(testId, c.platform)
          check tabOpen.kind == panelOpen.kind
          check (tabOpen.absence.len == 0) == (panelOpen.absence.len == 0)
          check (c.open.absence.len == 0) == (panelOpen.absence.len == 0)
          if c.platform == LinuxKey:
            # The decided exception: the reasons differ, the tab's W10 line
            # and the panel's discovery wording.
            check not tab.canRun(key, c.platform)
            check tab.runAbsence(key, c.platform) == unavailable
            check panel.runAbsence(testId, c.platform) == NotDiscoveredText
            inc onFailed
          else:
            check tab.runAbsence(key, c.platform) == panel.runAbsence(testId, c.platform)
            check tab.recordAbsence(key, c.platform) == panel.recordAbsence(testId, c.platform)
          inc compared
      check compared == 16
      check onFailed == 4
      tab.dispose()
      panel.dispose()
      feed.close()
      disposeRoot()

  test "W2: Open in Test Results asks the host to select the test":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      check vm.testsRequest.val.kind == tqNone
      check vm.testsLink(depthEntry) == selectTestRequest(depthTest)
      check vm.openInTests(depthEntry)
      check vm.testsRequests.val == 1
      check vm.testsRequest.val == selectTestRequest(depthTest)
      # A known test is selected, never shown unselected.
      check not vm.showTestsPanel(depthEntry)
      check vm.testsRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "W2, W3: an entry the catalog does not know shows the Tests panel with nothing selected":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      check vm.testsLink(runbookEntry) == showTestsPanelRequest()
      # The empty id is still refused: it never stands for "show the panel".
      check not vm.openInTests(runbookEntry)
      check vm.testsRequests.val == 0
      check vm.testsRequest.val.kind == tqNone
      check vm.showTestsPanel(runbookEntry)
      check vm.testsRequests.val == 1
      check vm.testsRequest.val == showTestsPanelRequest()
      # Asked again, the counter moves again.
      check vm.showTestsPanel(runbookEntry)
      check vm.testsRequests.val == 2
      # An entry the tab does not list asks for nothing.
      check vm.testsLink("RB-M9:no_such_test").kind == tqNone
      check not vm.showTestsPanel("RB-M9:no_such_test")
      check not vm.openInTests("RB-M9:no_such_test")
      check vm.testsRequests.val == 2
      # A view titles the link by its kind: `ShowTestsPanelTitle` for this
      # entry, its own words for a link that selects its test. The words
      # promise no selection.
      check vm.testsLink(runbookEntry).kind == tqShowPanel
      check vm.testsLink(depthEntry).kind == tqSelectTest
      check ShowTestsPanelTitle.len > 0
      check "select" notin ShowTestsPanelTitle.toLowerAscii
      vm.dispose()
      disposeRoot()

  test "W2, W10: after a failed catalog read the link shows the Tests panel; after a failed runs read it selects the test":
    createRoot proc(disposeRoot: proc()) =
      # Every platform's catalog read fails: no entry's catalog test is
      # known, so the link shows the panel with nothing selected.
      let failing = changesTestsFixture("tests-platforms")
      for o in failing.offers:
        failing.catalogErrors.add (platformKey(o.platform),
                                   "the test catalog could not be read: answered 503")
      let noCatalog = newChangesVM(failing, testRunsScope())
      noCatalog.load()
      noCatalog.selectTab(rtTests)
      check noCatalog.entryTest(depthEntry).testId == ""
      check noCatalog.testCells(depthEntry).len == 0
      check noCatalog.testsLink(depthEntry) == showTestsPanelRequest()
      check not noCatalog.openInTests(depthEntry)
      check noCatalog.testsRequests.val == 0
      check noCatalog.showTestsPanel(depthEntry)
      check noCatalog.testsRequests.val == 1
      check noCatalog.testsRequest.val == showTestsPanelRequest()
      noCatalog.dispose()

      # The platforms read fails too (`tests-runs-failing`): the same.
      let noPlatforms = tabOver("tests-runs-failing")
      check noPlatforms.testsNotice.startsWith(TestRunsUnavailablePrefix)
      check noPlatforms.testsLink(depthEntry) == showTestsPanelRequest()
      check noPlatforms.showTestsPanel(depthEntry)
      check noPlatforms.testsRequest.val == showTestsPanelRequest()
      noPlatforms.dispose()

      # Only the runs read fails: W10 says so and draws no marks, but the
      # catalog still names the test, and the link selects it.
      let noRuns = standInTab("tests-platforms", slSessionTestRuns,
                              "the test runs could not be read: answered 503")
      check noRuns.testsNotice.startsWith(TestRunsUnavailablePrefix)
      check noRuns.testCells(depthEntry).len == 0
      check noRuns.entryTest(depthEntry).testId == depthTest
      check noRuns.testsLink(depthEntry) == selectTestRequest(depthTest)
      check not noRuns.showTestsPanel(depthEntry)
      check noRuns.testsRequests.val == 0
      check noRuns.openInTests(depthEntry)
      check noRuns.testsRequests.val == 1
      check noRuns.testsRequest.val == selectTestRequest(depthTest)
      noRuns.dispose()
      disposeRoot()

  test "W2: while the catalogs load the link shows the Tests panel; once they answer it selects the test":
    createRoot proc(disposeRoot: proc()) =
      let scripted = changesTestsFixture("tests-platforms")
      let source = newStandInDataSource(standInSourceParams(label = scripted.label, over = scripted))
      source.holding.incl slTestCatalog
      let vm = newChangesVM(source, testRunsScope())
      vm.load()
      vm.selectTab(rtTests)
      check source.heldTestCatalogs.len == 4
      # Loading: no catalog test is known yet, so the link does not wait;
      # it shows the panel with nothing selected.
      check vm.entryTest(depthEntry).testId == ""
      check vm.testsLink(depthEntry) == showTestsPanelRequest()
      check not vm.openInTests(depthEntry)
      check vm.showTestsPanel(depthEntry)
      check vm.testsRequests.val == 1
      check vm.testsRequest.val == showTestsPanelRequest()
      # The catalogs answer: the same link selects the catalog test.
      source.heldTestCatalogs.releaseFrom()
      check vm.testsLink(depthEntry) == selectTestRequest(depthTest)
      check not vm.showTestsPanel(depthEntry)
      check vm.openInTests(depthEntry)
      check vm.testsRequests.val == 2
      check vm.testsRequest.val == selectTestRequest(depthTest)
      vm.dispose()
      disposeRoot()

  test "W2: a value derived from the link alone moves when the record that lists the entry loads":
    createRoot proc(disposeRoot: proc()) =
      let scripted = changesTestsFixture("tests-platforms")
      let source = newStandInDataSource(standInSourceParams(label = scripted.label, over = scripted))
      source.holding.incl slReviewRecord
      let vm = newChangesVM(source, testRunsScope())
      vm.load()
      let link = createMemo(proc(): TestsRequestKind = vm.testsLink(depthEntry).kind)
      check link.val == tqNone
      source.heldReviewRecords.releaseFrom()
      check link.val == tqSelectTest
      vm.dispose()
      disposeRoot()

  test "a request to select a test needs its id":
    expect ValueError:
      discard selectTestRequest("")
    check selectTestRequest(depthTest).kind == tqSelectTest
    check selectTestRequest(depthTest).testId == depthTest
    check showTestsPanelRequest().kind == tqShowPanel
    check showTestsPanelRequest().testId == ""

  test "W1, W2 on P3's Tests stories: all passing, all pending and no spec changes have test runs":
    # The all-passing, all-pending and no-spec-changes stories of the
    # Changes panel draw W1's marks and W2's link in their Tests tab, so
    # each needs a source whose test-run reads answer: only
    # `tests-runs-failing` shows W10 on purpose.
    createRoot proc(disposeRoot: proc()) =
      for name in ["tests-all-passing", "tests-all-pending", "tests-no-spec-changes"]:
        check name in ChangesTestsFixtureNames
      let slowTest = relayTestId("test_slow_station_is_told_to_slow_down")

      # All passing: the plan says passing, and a run passed every test on
      # the three platforms it ran on.
      let passing = tabOver("tests-all-passing")
      check passing.testsNotice == ""
      for g in passing.tests:
        for e in g.entries: check e.status == vsPassing
      check passing.cellLine(depthEntry) == @["Linux x86-64 passed", "Linux arm64 not run",
                                              "macOS arm64 passed", "Windows x86-64 passed"]
      check passing.cellLine(boundEntry) == @["Linux x86-64 passed", "Linux arm64 not run",
                                              "macOS arm64 passed", "Windows x86-64 passed"]
      check passing.testCells(runbookEntry).len == 0
      check passing.openInTests(depthEntry)
      check passing.testsRequest.val == selectTestRequest(depthTest)
      passing.dispose()

      # All pending: the plan says pending and nothing has run yet, so every
      # cell is `not run` (W1's `·`), and the link is there.
      let pending = tabOver("tests-all-pending")
      check pending.testsNotice == ""
      for g in pending.tests:
        for e in g.entries: check e.status == vsPending
      check pending.cellLine(boundEntry) == @["Linux x86-64 not run", "Linux arm64 not run",
                                              "macOS arm64 not run", "Windows x86-64 not run"]
      for key in [depthEntry, slowEntry, boundEntry]:
        check pending.testCells(key).len == 4
        for c in pending.testCells(key): check c.cell.status == tsNotRun
      check pending.openInTests(boundEntry)
      check pending.testsRequest.val == selectTestRequest(boundTest)
      pending.dispose()

      # No spec changes: the code-only change's two entries, with the
      # finished run's cells.
      let codeOnly = tabOver("tests-no-spec-changes")
      check codeOnly.notice == ""
      check codeOnly.testsNotice == ""
      check codeOnly.entries == @[depthEntry, slowEntry]
      check codeOnly.cellLine(depthEntry) == @["Linux x86-64 failed", "Linux arm64 not run",
                                               "macOS arm64 passed", "Windows x86-64 failed"]
      check codeOnly.cellLine(slowEntry) == @["Linux x86-64 passed", "Linux arm64 not run",
                                              "macOS arm64 passed", "Windows x86-64 passed"]
      check codeOnly.openInTests(slowEntry)
      check codeOnly.testsRequest.val == selectTestRequest(slowTest)
      codeOnly.dispose()
      disposeRoot()

  test "the open entries survive a restart; a source without test runs leaves P3's tab as it was":
    createRoot proc(disposeRoot: proc()) =
      let vm = tabOver("tests-platforms")
      check vm.toggleEntry(depthEntry)
      vm.restart()
      check vm.isOpen(depthEntry)
      vm.dispose()
      let plain = changesOver("populated")
      plain.selectTab(rtTests)
      check plain.notice == ""
      check plain.testsNotice.startsWith(TestRunsUnavailablePrefix)
      check plain.testCells(depthEntry).len == 0
      plain.dispose()
      disposeRoot()

type AnsweringSource = ref object of ScriptedActionSource
  ## A scripted source whose diff, or a file's hunks, answer as the test
  ## says: the scripted source answers only served or `missing`, never a
  ## failed read, a route not provided, a capture that did not finish or a
  ## session the server does not know, which a live source answers.
  answersDiff, answersFile: bool
  diffAnswer: DataResult[SessionDiff]
  fileAnswer: DataResult[ChangedFile]

method loadChangeDiff(source: AnsweringSource; sessionId, base: string;
                      done: SessionDiffCallback) =
  if source.answersDiff: done(source.diffAnswer)
  else: procCall ScriptedActionSource(source).loadChangeDiff(sessionId, base, done)

method loadFileDiff(source: AnsweringSource; sessionId, base, path: string;
                    done: FileDiffCallback) =
  if source.answersFile: done(source.fileAnswer)
  else: procCall ScriptedActionSource(source).loadFileDiff(sessionId, base, path, done)

proc answering(review: TaskReview; held = true; diff = relayChange()): AnsweringSource =
  ## `diff` (the relay change) against the merge base, with `review` for
  ## its task; without `held`, no record at all (`missing`).
  result = AnsweringSource(label: "live answers", effects: true,
                           script: newActionScript())
  if held: result.reviews.add (RelayTaskId, review)
  result.addDiff(RelaySessionId, SinceMain, diff)

proc changesWith(source: AnsweringSource): ChangesVM =
  result = newChangesVM(source, relayScope())
  result.load()

proc tabsShown(vm: ChangesVM): seq[ReviewTab] =
  for t in vm.tabs: result.add t.tab

proc branchFile(path, status, category: string): BranchFileChange =
  BranchFileChange(path: path, status: status, category: category)

proc relayBranch(stage = bsWorking; alias = ""): BranchChanges =
  ## The relay session's branch: two of the diff's files committed
  ## (`specs/Relay-Backpressure.md`, `src/relay/queue.py`), and one
  ## committed path the diff does not touch (`src/relay/limits.py`). The
  ## diff's other files are not committed on it yet.
  BranchChanges(repo: "relay", branch: "relay-backpressure", sessionAlias: alias,
    stage: stage,
    record: BranchRecord(
      specFiles: @[branchFile("specs/Relay-Backpressure.md", "modified", "spec")],
      implementationFiles: @[branchFile("src/relay/queue.py", "modified", "implementation"),
                             branchFile("src/relay/limits.py", "added", "implementation")]),
    byCommit: @[BranchChangeGroup(key: "1a2b3c4", label: "bound the queue", kind: "commit")])

suite "a live source's answers: plan not served, the ranges, a failed diff, the branch":
  test "a plan the source cannot serve: four tabs, two of them not available":
    let vm = changesWith(answering(TaskReview(hasPlan: false, unavailable: @[
      UnavailablePart(name: PlanChecksPart, reason: urNotServed),
      UnavailablePart(name: ImplementationDetailsPart, reason: urNotServed)])))
    check vm.state.val == asReady
    check vm.tabsShown == @[rtSpecChanges, rtTests, rtImplementation, rtCode]
    for t in vm.tabs:
      check t.counted == (t.tab in [rtSpecChanges, rtCode])
      if t.tab in [rtTests, rtImplementation]:
        check t.count == 0
        check not t.empty
    vm.selectTab(rtTests)
    check vm.notice == "Not available: this Agent Harbor version does not provide the plan's checks"
    vm.selectTab(rtImplementation)
    check vm.notice ==
      "Not available: this Agent Harbor version does not provide implementation details"
    vm.dispose()

  test "any part unavailable is a plan not served; none, or no record, is no plan":
    let onePart = changesWith(answering(TaskReview(hasPlan: false, unavailable: @[
      UnavailablePart(name: "the plan", reason: urNotServed)])))
    check onePart.tabsShown == @[rtSpecChanges, rtTests, rtImplementation, rtCode]
    for t in onePart.tabs: check t.counted == (t.tab in [rtSpecChanges, rtCode])
    onePart.selectTab(rtTests)
    check onePart.notice == "Not available: this Agent Harbor version does not provide the plan's checks"
    let noPlan = changesWith(answering(TaskReview(hasPlan: false)))
    check noPlan.tabsShown == @[rtSpecChanges, rtCode]
    let notHeld = changesWith(answering(TaskReview(), held = false))
    check notHeld.state.val == asReady
    check notHeld.tabsShown == @[rtSpecChanges, rtCode]
    onePart.dispose()
    noPlan.dispose()
    notHeld.dispose()

  test "a session the server does not know is the panel's error":
    let s = answering(TaskReview(record: relayRecord(), hasPlan: true))
    s.answersDiff = true
    s.diffAnswer = sessionUnknownResult[SessionDiff]("404 Session Not Found")
    let vm = changesWith(s)
    check vm.state.val == asError
    check vm.error.val == "Session not found"
    s.answersDiff = false
    vm.restart()
    check vm.state.val == asReady
    check vm.error.val == ""
    vm.dispose()

  test "a failed diff, a route not provided, a capture not finished, a diff not held":
    let s = answering(TaskReview(record: relayRecord(), hasPlan: true))
    s.answersDiff = true
    let cases = [
      (failure[SessionDiff]("500 Internal Server Error"), "Could not read the session's changes"),
      (notProvidedResult[SessionDiff]("404 API route not found"),
       "Not available: this Agent Harbor version does not provide the session's changes"),
      (DataResult[SessionDiff](error: "503 inspection_in_progress", stillCapturing: true),
       "Agent Harbor did not finish capturing this session's changes"),
      (missingResult[SessionDiff]("no session"), "No diff data")]
    for (answer, text) in cases:
      s.diffAnswer = answer
      let vm = changesWith(s)
      check vm.state.val == asReady
      check vm.tabLine[1] == "Tests 5"
      vm.selectTab(rtCode)
      check vm.notice == text
      vm.dispose()

  test "a file's hunks: not provided, could not be read, or not held":
    # `src/relay/queue.py` is opened by the reader; the spec files'
    # hunks are read with the diff, and say the same.
    let s = answering(TaskReview(record: relayRecord(), hasPlan: true))
    s.answersFile = true
    let cases = [
      (notProvidedResult[ChangedFile]("404 API route not found"),
       "Not available: this Agent Harbor version does not provide this file"),
      (failure[ChangedFile]("500 Internal Server Error"), "Could not read src/relay/queue.py"),
      (missingResult[ChangedFile]("no such file"), "no such file")]
    for (answer, text) in cases:
      s.fileAnswer = answer
      let vm = changesWith(s)
      vm.selectTab(rtCode)
      vm.selectFile("src/relay/queue.py")
      check vm.fileDiff("src/relay/queue.py").state == fdFailed
      check vm.fileDiff("src/relay/queue.py").error == text
      let spec = vm.fileDiff("specs/Relay-Metrics.md")
      check spec.state == fdFailed
      check spec.error == text.replace("src/relay/queue.py", "specs/Relay-Metrics.md")
      vm.dispose()

  test "a branch record that could not be read keeps the diff, files and cards":
    let served = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true)))
    let reasons = [(urCouldNotRead, ChangesRecordPart, "Could not read the branch's changes"),
                   (urNotRecorded, ChangesRecordPart, "No branch changes are recorded for this session"),
                   (urNotProvided, BranchChangesPart,
                    "Not available: this Agent Harbor version does not provide the branch's changes")]
    for (reason, part, text) in reasons:
      let vm = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true,
        unavailable: @[UnavailablePart(name: part, reason: reason)])))
      check vm.state.val == asReady
      check vm.branchNotice == text
      check vm.branchHeader == ""
      check vm.rangeLabels.len == 0
      check vm.tabLine == served.tabLine
      check vm.cardLine == served.cardLine
      check vm.files.len == served.files.len
      for row in vm.files: check row.mark == ""
      vm.dispose()
    served.dispose()

  test "Code's two ranges: the diff's files, then the committed paths it does not touch":
    let vm = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true,
                                              changes: some(relayBranch()))))
    check vm.rangeLabels == @["This session's changes", "Committed on relay-backpressure"]
    check vm.branchNotice == ""
    vm.selectTab(rtCode)
    vm.setQuery("relay/")
    check vm.paths == @["src/relay/queue.py", "src/relay/backlog.py",
      "src/relay/old_buffer.py",
      "src/relay/transports/websocket/framing/compression/deflate/window/encoder.py",
      "src/relay/limits.py"]
    var marks: seq[string]
    for row in vm.files: marks.add row.mark
    let notYet = "Not committed on relay-backpressure yet"
    check marks == @["", notYet, notYet, notYet, "Not in this session's changes"]
    var committedOnly: seq[bool]
    for row in vm.files: committedOnly.add row.committedOnly
    check committedOnly == @[false, false, false, false, true]
    check vm.files[^1].file.status == csAdded
    vm.setQuery("specs/")
    check vm.paths == @["specs/Relay-Backpressure.md", "specs/Relay-Metrics.md"]
    check vm.files[0].mark == ""
    check vm.files[1].mark == notYet
    # The keyboard steps onto the branch's row, which opens to say why it
    # has no hunks.
    vm.setQuery("relay/")
    vm.selectFile("src/relay/transports/websocket/framing/compression/deflate/window/encoder.py")
    check vm.stepFile(1)
    check vm.selectedFile.val == "src/relay/limits.py"
    check vm.selectedPosition == "5 of 5"
    check not vm.stepFile(1)
    check vm.fileDiff("src/relay/limits.py").state == fdFailed
    check vm.fileDiff("src/relay/limits.py").error == "Not in this session's changes"
    vm.dispose()

  test "a diff with no files keeps the branch's rows, and the filter can hide them":
    let vm = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true,
      changes: some(relayBranch())), diff = ChangeDiff()))
    vm.selectTab(rtCode)
    check vm.notice == ""
    check vm.paths == @["specs/Relay-Backpressure.md", "src/relay/queue.py",
                        "src/relay/limits.py"]
    for row in vm.files: check row.mark == "Not in this session's changes"
    check vm.filesNotice == ""
    vm.setQuery("no such file")
    check vm.paths.len == 0
    check vm.filesNotice == "No files match the current filters"
    vm.dispose()

  test "a branch record with nothing to show says why":
    var noBranch = relayBranch()
    noBranch.branch = ""
    var nothing = relayBranch()
    nothing.record = BranchRecord()
    nothing.byCommit = @[]
    var addsUpToNothing = relayBranch()
    addsUpToNothing.record = BranchRecord()
    let texts = [(noBranch, "No branch changes are recorded for this session"),
                 (nothing, "Nothing on relay-backpressure is waiting to land, or Agent " &
                           "Harbor found no branch to compare it with"),
                 (addsUpToNothing, "The commits on relay-backpressure add up to no file changes")]
    for (changes, text) in texts:
      let vm = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true,
                                                changes: some(changes))))
      check vm.branchNotice == text
      vm.dispose()

  test "the branch header: repository, branch and stage, with the alias":
    let stages = [(bsWorking, "working"), (bsWaitingForReview, "waiting for review"),
                  (bsLanding, "landing")]
    for (stage, word) in stages:
      let vm = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true,
                                                changes: some(relayBranch(stage)))))
      check vm.branchHeader == "relay \xC2\xB7 relay-backpressure \xC2\xB7 " & word
      vm.dispose()
    let aliased = changesWith(answering(TaskReview(record: relayRecord(), hasPlan: true,
      changes: some(relayBranch(bsWaitingForReview, alias = "relay-fix")))))
    check aliased.branchHeader ==
      "relay \xC2\xB7 relay-backpressure (relay-fix) \xC2\xB7 waiting for review"
    aliased.dispose()
