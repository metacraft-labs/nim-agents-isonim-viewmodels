## A live session that holds an agent's question, followed by the session
## timeline: `SessionTimelineVM` over `LiveDataSource` against a real, private
## Agent Harbor server running Agent Harbor's `mock-agent` on a scenario.
##
## No mocks. `ah server start` runs through nim-agent-harbor's
## `testing/real_server` (fresh state, loopback, its own API key), and the
## session is a `mockAgentTask` (`testing/server_launch`): no sandbox, repo
## mode `none`, an `in_place` working copy, an empty model. Its agent is
## Agent Harbor's own `mock-agent` playing Agent Harbor's own scenario
## `tests/scenarios/e2e/agent_question_confirm.yaml`, in which the agent asks
## the human to confirm a deletion ("Delete temp/scratch.tmp?") through an ACP
## `session/request_permission`. The source's streams run on its worker
## threads; the test is the host and calls `pump()`, as a UI loop does.
##
## What is asserted, live:
##
## 1. The session's events show with their presentations from nim-agents'
##    `session_event_types` table: every event the server sent is a type the
##    table names, and no line of the timeline is a type's bare name (the
##    fallback for a type with no words). The operator's prompt is the turn's
##    label. The session is followed live from its start until the server
##    says it ended and its history stopped growing.
##
## And, PENDING, each reported as a skip with its reason and run by its
## variable (it fails until its reason is gone):
##
## 2. While the server holds the question, the timeline shows it: one line
##    with the question's own prompt, in the `warning` role (unanswered), and
##    the server's history holds the `agent_question` with no answer after
##    it. Pending: the session never holds. `ah` 0.6.17 approves an ACP
##    agent's `session/request_permission` automatically instead of holding
##    it as a question, and `mock-agent` plays the scenario's `agentQuestion`
##    step as an `AskUserQuestion` tool call that does not wait (measured
##    against `ah` 0.6.17 and Agent Harbor's `mock-agent` on 2026-12-02: the
##    session ran on to its tool call and result, and sent no
##    `agent_question`). `CT_PENDING_LIVE_HELD_TIMELINE=1` runs it.
## 3. The inbox shows the held question as a held card. Pending: the hold
##    above, and `ah` 0.6.17 answers the inbox's stream and cursor routes
##    with 404. `CT_PENDING_LIVE_INBOX_HELD=1` runs it.
## 4. An answer typed for the question reaches the server and the session
##    moves on past it. Pending: the hold above, and typing an answer into a
##    held question in the hosts. `CT_PENDING_LIVE_ANSWER=1` runs it.
##
## What it needs, and how it fails without it (a skipped suite would read as
## a pass): the server (`ah` on PATH, or `AH_SERVER_BIN`), `mock-agent`
## (`MOCK_AGENT_BIN`, on PATH, or the workspace's agent-harbor build:
## `ah/agent-harbor/target/{debug,release}/mock-agent` above this checkout,
## from `cargo build -p mock-agent --bin mock-agent` there) and the scenario
## (`AH_SCENARIO_DIR`, or `ah/agent-harbor/tests/scenarios/e2e` in the
## workspace holding this checkout). `MOCK_AGENT_BIN`, `AH_SCENARIO_DIR` and
## `AH_SERVER_BIN` are also what Agent Harbor's CI test kit sets
## (codetracer-pm spec/GUI/Agent-Harbor-Front-End.md, "The artefact").
## Each case fails, naming each one that is missing and every place it was
## looked for.
##
## Checks sit outside the reactive roots on purpose: a `check` inside a
## closure records its failure in a global and the case still reports OK, so
## each case collects what it saw and asserts afterwards. Native only.

import std/[json, monotimes, os, strutils, times, unittest]
import isonim/core/owner
import nim_everywhere
import nim_agent_harbor
import nim_agent_harbor/testing/[real_server, server_launch]
import nim_agents/agent_harbor/session_event_types
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ./support/session_end

const
  apiKey = "viewmodels-live-held-question-key"
  ScenarioFile = "agent_question_confirm.yaml"
  Prompt = "Delete the scratch file in the temp directory"
    ## The scenario's user input: mock-agent answers the prompt it expects.
  QuestionPrompt = "Delete temp/scratch.tmp?"

proc scenarioPath(): string =
  ## The scenario, from `AH_SCENARIO_DIR` or the workspace's agent-harbor
  ## checkout above this one; "" when neither has it.
  let fromEnv = getEnv("AH_SCENARIO_DIR")
  if fromEnv.len > 0:
    return (if fileExists(fromEnv / ScenarioFile): fromEnv / ScenarioFile else: "")
  var dir = currentSourcePath().parentDir
  while true:
    let candidate = dir / "ah" / "agent-harbor" / "tests" / "scenarios" /
                    "e2e" / ScenarioFile
    if fileExists(candidate): return candidate
    let parent = dir.parentDir
    if parent == dir or parent.len == 0: return ""
    dir = parent

proc workspaceAgentHarbor(rel: string): string =
  ## `ah/agent-harbor/<rel>` in the nearest directory above this checkout
  ## that has it; "" when none does.
  var dir = currentSourcePath().parentDir
  while true:
    let candidate = dir / "ah" / "agent-harbor" / rel
    if fileExists(candidate): return candidate
    let parent = dir.parentDir
    if parent == dir or parent.len == 0: return ""
    dir = parent

proc mockAgentPath(): string =
  ## `mock-agent`: `MOCK_AGENT_BIN`, then `PATH` (`mockAgentBinary`), then the
  ## workspace's agent-harbor build, release before debug; "" when none has
  ## it. A `MOCK_AGENT_BIN` that names a missing or non-executable file is
  ## refused, not passed over: whoever set it meant that binary, and falling
  ## back would test a different one.
  let named = getEnv("MOCK_AGENT_BIN")
  if named.len > 0:
    return (if fileExists(named) and fpUserExec in getFilePermissions(named): named
            else: "")
  result = mockAgentBinary()
  if result.len == 0:
    for profile in ["release", "debug"]:
      result = workspaceAgentHarbor("target" / profile / "mock-agent")
      if result.len > 0: return

proc pumpUntil(source: LiveDataSource; done: proc(): bool;
               seconds = 60): bool =
  ## Pumps as a UI loop would until `done` holds or the deadline passes.
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard source.pump()
    if done(): return true
    sleep(20)
  false

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc startHeldSession(server: RealServer; mockAgent, scenario: string): string =
  ## Starts the scenario's session and returns its id.
  let work = server.root / "work"
  createDir(work)
  let created = server.creator.createTask(
    mockAgentTask(work, Prompt, mockAgent, scenario))
  doAssert created.sessionIds.len == 1
  created.sessionIds[0]

proc history(server: RealServer; id: string): seq[JsonNode] =
  ## The session's events, oldest first.
  let page = server.creator.readEventHistoryJson(id, limit = 500)
  for e in page{"events"}: result.add e

proc heldQuestion(events: seq[JsonNode]): JsonNode =
  ## The last `agent_question` the session holds: one with no answer
  ## (`session_resumed`) after it, or nil.
  for e in events:
    case e{"type"}.getStr
    of "agent_question": result = e
    of "session_resumed": result = nil
    else: discard

let binary = serverBinary()
let mockAgent = mockAgentPath()
let scenario = scenarioPath()

template needsHarness(body: untyped) =
  var missing: seq[string]
  if binary.len == 0:
    missing.add "the server: `ah` is not on PATH and AH_SERVER_BIN is unset"
  if mockAgent.len == 0:
    let named = getEnv("MOCK_AGENT_BIN")
    if named.len > 0:
      missing.add "mock-agent: MOCK_AGENT_BIN is set to " & named &
        ", which is not an executable file (it is not looked for elsewhere " &
        "while MOCK_AGENT_BIN is set)"
    else:
      missing.add "mock-agent: MOCK_AGENT_BIN is unset, it is not on PATH, " &
        "and no ah/agent-harbor/target/{release,debug}/mock-agent is above " &
        "this checkout (`cargo build -p mock-agent --bin mock-agent` in the " &
        "workspace's agent-harbor)"
  if scenario.len == 0:
    missing.add ScenarioFile & ": AH_SCENARIO_DIR is unset and no " &
      "ah/agent-harbor checkout holds it"
  if missing.len > 0:
    echo "cannot run: " & missing.join("; ")
    fail()
  else:
    body

type Seen = object
  settled: bool                ## the server said the session ended
  held: bool                   ## the server's history held the question
  heldRequest: string          ## its request id
  types: seq[string]           ## every event type the server sent
  lines: seq[TimelineLine]     ## the timeline once the question was held
  questionLines: seq[TimelineLine]

proc followUntilHeld(server: RealServer; id: string; source: LiveDataSource): Seen =
  ## Follows the session's timeline until the server's history holds the
  ## question and the timeline shows a line with its prompt.
  var seen = Seen()
  createRoot proc(disposeRoot: proc()) =
    let vm = newSessionTimelineVM(source, id)
    vm.load()
    discard source.pumpUntil(proc(): bool =
      let q = heldQuestion(server.history(id))
      if q.isNil: return false
      vm.expandAll()
      for line in vm.lines:
        if QuestionPrompt in line.text: return true
      false)
    let events = server.history(id)
    let q = heldQuestion(events)
    seen.held = not q.isNil
    if seen.held: seen.heldRequest = q{"request"}.getStr
    for e in events:
      let t = e{"type"}.getStr
      if t notin seen.types: seen.types.add t
    vm.expandAll()
    seen.lines = vm.lines
    for line in seen.lines:
      if QuestionPrompt in line.text: seen.questionLines.add line
    vm.dispose()
    disposeRoot()
  seen

proc followUntilSettled(server: RealServer; id: string;
                        source: LiveDataSource): Seen =
  ## Follows the session's timeline live from its start until the server says
  ## the session ended and its history stopped growing, then until the
  ## timeline has drawn the whole history (its line count unchanged for a
  ## second of pumping).
  var seen = Seen()
  createRoot proc(disposeRoot: proc()) =
    let vm = newSessionTimelineVM(source, id)
    vm.load()
    discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
    # The source's streams keep receiving on its worker threads while this
    # waits; the pumping below drains what they received into the timeline.
    seen.settled = server.creator.waitForSettled(id, seconds = 90)
    var count = -1
    var stableSince = getMonoTime()
    discard source.pumpUntil(proc(): bool =
      vm.expandAll()
      let n = vm.lines.len
      if n != count:
        count = n
        stableSince = getMonoTime()
      getMonoTime() - stableSince >= initDuration(seconds = 1), seconds = 30)
    for e in server.history(id):
      let t = e{"type"}.getStr
      if t notin seen.types: seen.types.add t
    vm.expandAll()
    seen.lines = vm.lines
    vm.dispose()
    disposeRoot()
  seen

suite "a live session's events in the session timeline":
  test "every event shows with its presentation, followed live to the end":
    needsHarness:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.startHeldSession(mockAgent, scenario)
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      let seen = server.followUntilSettled(id, source)
      checkpoint "event types the server sent: " & seen.types.join(", ")
      check seen.settled
      check seen.types.len > 0

      # 1. Every event the server sent is a type the table names; no line is
      #    a type's bare name; the operator's prompt is the turn's label.
      for t in seen.types:
        checkpoint t
        check isSessionEventType(t)
      for line in seen.lines:
        for entry in SessionEventTypes:
          if line.text == entry.wire.replace('_', ' '):
            checkpoint "a bare type name: " & line.text
            check entry.presentation == sepGenericRow
      var labels: seq[string]
      for line in seen.lines:
        if line.textRole == "label": labels.add line.text
      check Prompt in labels

suite "PENDING: the held question in the timeline and the inbox, and its answer":
  test "the timeline shows the held question in the warning role":
    if getEnv("CT_PENDING_LIVE_HELD_TIMELINE") != "1":
      echo "  SKIP: PENDING until Agent Harbor holds an ACP agent's " &
        "permission request as a question (`ah` 0.6.17 approves it " &
        "automatically, and mock-agent's question step does not wait). " &
        "CT_PENDING_LIVE_HELD_TIMELINE=1 runs it."
      skip()
    else:
      needsHarness:
        let server = startServer(binary, apiKey)
        defer: server.stop()
        let id = server.startHeldSession(mockAgent, scenario)
        let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
        defer: source.close()
        let seen = server.followUntilHeld(id, source)
        checkpoint "event types the server sent: " & seen.types.join(", ")
        check seen.held
        check seen.heldRequest.len > 0
        check "agent_question" in seen.types
        check seen.questionLines.len == 1
        if seen.questionLines.len == 1:
          check seen.questionLines[0].textRole == "warning"

  test "the inbox shows the held question as a held card":
    if getEnv("CT_PENDING_LIVE_INBOX_HELD") != "1":
      echo "  SKIP: PENDING until a session holds its question (above) and " &
        "Agent Harbor serves the inbox's stream and cursor routes (`ah` " &
        "0.6.17 answers them 404). CT_PENDING_LIVE_INBOX_HELD=1 runs it."
      skip()
    else:
      needsHarness:
        let server = startServer(binary, apiKey)
        defer: server.stop()
        let id = server.startHeldSession(mockAgent, scenario)
        let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
        defer: source.close()
        discard server.followUntilHeld(id, source)
        var blockedQuestion = false
        var state = asIdle
        createRoot proc(disposeRoot: proc()) =
          let vm = newInboxVM(source, cursorName = "default", showPages = true)
          vm.load()
          discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
          discard source.pumpUntil(proc(): bool =
            for item in vm.snapshot.items:
              if item.session.id == id and item.kind == ikBlockedQuestion:
                return true
            false, seconds = 30)
          state = vm.state.val
          for item in vm.snapshot.items:
            if item.session.id == id and item.kind == ikBlockedQuestion:
              blockedQuestion = true
          vm.dispose()
          disposeRoot()
        check state == asReady
        check blockedQuestion

  test "an answer reaches the server and the session moves on":
    if getEnv("CT_PENDING_LIVE_ANSWER") != "1":
      echo "  SKIP: PENDING until a session holds its question (above) and " &
        "an answer can be typed into a held question in the hosts. " &
        "CT_PENDING_LIVE_ANSWER=1 runs it."
      skip()
    else:
      needsHarness:
        let server = startServer(binary, apiKey)
        defer: server.stop()
        let id = server.startHeldSession(mockAgent, scenario)
        let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
        defer: source.close()
        let seen = server.followUntilHeld(id, source)
        require seen.held
        var answered = false
        var result: DataResult[ActionReceipt]
        source.submitAction(answerQuestion(id, seen.heldRequest,
                                           decision = "approve"),
          proc(got: DataResult[ActionReceipt]) =
            answered = true
            result = got)
        discard source.pumpUntil(proc(): bool = answered, seconds = 30)
        check answered
        check result.ok
        # The session moves on: the question is no longer held, and an
        # event after it arrives.
        let movedOn = source.pumpUntil(proc(): bool =
          heldQuestion(server.history(id)).isNil, seconds = 60)
        check movedOn
