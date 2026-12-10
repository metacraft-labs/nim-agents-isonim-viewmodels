## Every Agent Harbor session event type is shown in a session's activity
## timeline (`SessionTimelineVM`): as a line of its own, as a deliberate
## generic row named by its type, folded into the wait or the event it
## refines, or not at all because it is metadata other lines use, as
## nim-agents' `session_event_types` table decides for each of the 71.
##
## Each type is sent alone, in its wire shape, as the only event of a
## session served by the seam's own `TimelineDataSource`, and the timeline
## is loaded over it as a host loads it. Then:
##
## - a type with a line of its own, or a generic row, shows exactly one
##   line, with text, and a generic row's text is its type with `_` as
##   spaces;
## - a type that refines a wait or another event, or is metadata other
##   lines use, shows no line of its own;
## - the blocking waits and spend read in the roles a host colours: an
##   approval, a sign-in and a tripped budget wait for the operator
##   (`warning`, as a question does), a spend warning is a `warning` too,
##   a completed turn is `quiet`, and the operator's input is a `label`.
##
## nim-agents' own test holds the table to Agent Harbor's published list of
## types; this one holds the session view to the table. No test doubles:
## every source and fold is production, and every expected line and role is
## written out by hand.

import std/[json, strutils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents/agent_harbor/session_event_types

const Session = "5ca1ab1e-0f01-4f00-8000-00000000f0e1"

proc stamp(body: JsonNode): JsonNode =
  result = body.copy
  result["timestamp"] = %3_000_000

proc sampleOf(wire: string): JsonNode =
  ## One event of type `wire`: bare, except where a real one always carries
  ## the fields its line is built from (an empty log or thought is no line;
  ## an orchestration always has its `kind`).
  case wire
  of "log": %*{"type": wire, "level": "info", "message": "compiling"}
  of "thought": %*{"type": wire, "thought": "the test fails first"}
  of "orchestration": %*{"type": wire, "kind": "review_requested"}
  else: %*{"type": wire}

proc linesFor(event: JsonNode): seq[TimelineLine] =
  ## The lines a session whose only event is `event` shows.
  var shown: seq[TimelineLine]
  createRoot proc(disposeRoot: proc()) =
    let source = newTimelineDataSource(@[(Session, @[stamp(event)])],
                                       label = "one event")
    let vm = newSessionTimelineVM(source, Session)
    vm.load()
    shown = vm.lines
    vm.dispose()
    disposeRoot()
  shown

proc only(event: JsonNode): TimelineLine =
  let lines = linesFor(event)
  doAssert lines.len == 1, $lines.len & " lines for " & $event
  lines[0]

suite "every session event type is shown":
  test "a line, a generic row, or folded into what it refines, for each of the 71":
    check SessionEventTypes.len == 71
    for entry in SessionEventTypes:
      checkpoint entry.wire
      let lines = linesFor(sampleOf(entry.wire))
      case entry.presentation
      of sepRefinesWait, sepRefinesEvent, sepMetadata:
        check lines.len == 0
      of sepGenericRow, sepOwnLine:
        check lines.len == 1
        if lines.len == 1:
          check lines[0].text.strip.len > 0
          let generic = entry.wire.replace('_', ' ')
          if entry.presentation == sepGenericRow:
            check lines[0].text == generic
          else:
            check lines[0].text != generic

suite "the blocking waits, spend and the turn":
  test "an approval waits for the operator, named by its category":
    let line = only(%*{"type": "approval_required", "request": "appr-7",
                       "category": "publication.approve",
                       "summary": "Publish release 2.0"})
    check line.text == "Approval required (publication.approve)"
    check line.textRole == "warning"

  test "a sign-in waits for the operator":
    let line = only(%*{"type": "login_required", "request": "login-3",
                       "provider": "gemini", "surface": ""})
    check line.text == "Sign-in required (gemini)"
    check line.textRole == "warning"

  test "a tripped budget waits for the operator":
    let line = only(%*{"type": "budget_circuit_breaker_tripped",
                       "scope": "branch", "window": "daily", "unit": "usd",
                       "limit": 5_000_000, "spent": 5_010_000,
                       "hard_limit_percent": 100,
                       "suggested_top_up": 1_000_000})
    check line.text ==
      "Budget limit reached: $5.01 of the $5.00 daily limit (branch)"
    check line.textRole == "warning"

  test "a spend warning is a warning":
    let line = only(%*{"type": "spend_warning", "scope": "branch",
                       "window": "daily", "unit": "usd", "limit": 5_000_000,
                       "spent": 4_000_000, "soft_warn_percent": 80})
    check line.text == "Spend warning: $4.00 of the $5.00 daily limit (branch)"
    check line.textRole == "warning"

  test "an approved override is a quiet line":
    let line = only(%*{"type": "budget_override_approved", "override_id": "o",
                       "scope": "branch", "window": "daily", "unit": "usd",
                       "delta": 1_000_000, "new_limit": 6_000_000,
                       "approved_by": "p-1", "reason": "demo day"})
    check line.text == "Budget raised by $1.00 to $6.00 (daily, branch)"
    check line.textRole == "quiet"

  test "a completed turn is a quiet line":
    let line = only(%*{"type": "turn_complete", "stop_reason": "end_turn",
                       "input_tokens": 800, "output_tokens": 120})
    check line.text == "Turn complete (end turn; 800 tokens in, 120 out)"
    check line.textRole == "quiet"

suite "what an approval would do":
  test "expanded, an approval shows its category and what it would do":
    createRoot proc(disposeRoot: proc()) =
      let source = newTimelineDataSource(@[(Session, @[stamp(%*{
        "type": "approval_required", "request": "appr-7",
        "category": "publication.approve",
        "summary": "Publish release 2.0 to the public registry"})])],
        label = "one approval")
      let vm = newSessionTimelineVM(source, Session)
      vm.load()
      check vm.lines.len == 1
      let approval = vm.lines[0]
      check approval.text == "Approval required (publication.approve)"
      check approval.expandable
      vm.toggle(approval.id)
      var details: seq[string]
      for line in vm.lines:
        if line.level == 2: details.add line.text
      check "Category: publication.approve" in details
      check "If approved: Publish release 2.0 to the public registry" in details
      vm.dispose()
      disposeRoot()
