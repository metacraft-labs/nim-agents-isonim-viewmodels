## tests/support/session_end.nim -- waits for a probe session on a real
## Agent Harbor server to end, for the tests that follow one live
## (`test_live_session_activity`, `test_node_follower_sessions`).
##
## "Ended" is what the server says, not a quiet spell: the session's report
## gives a final status (the status the sources decide on: one in a final
## state is read once, not followed live) and its history's newest event is
## that final `status` event, so the history holds every event the session
## will write. A probe session's history can stay unchanged for seconds while
## it still runs: measured against `ah` 0.6.17 on a loaded host
## (2026-11-29), 8 events and `running` for 7 s, then `interrupted`, then the
## `failed` status events and logs within the next second, the history
## reaching `failed` about 100 ms before the report did. Waiting for two
## quiet seconds therefore took a running session for an ended one.

import std/[json, monotimes, os, times, unittest]
import nim_agent_harbor
import nim_agents_isonim_viewmodels/agent_harbor/session_follows

proc newestEvent(client: HarborClient; id: string): tuple[total: int, event: JsonNode] =
  ## The history's `total_count` and its newest event (nil when it has none).
  let history = client.readEventHistoryJson(id, limit = 1)
  let events = history{"events"}
  (history{"total_count"}.getInt(),
   if events.isNil or events.len == 0: nil else: events[0])

proc waitForEnd*(client: HarborClient; id: string; seconds = 60): bool =
  ## Until session `id` has ended (see the module's header), polling the
  ## server; false, with what was last read as a `checkpoint`, if it has not
  ## within `seconds`. Use as `require client.waitForEnd(id)`: a session that
  ## never ends fails the case loudly instead of being read as ended.
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  var status = ""
  var total = 0
  var newest = "none"
  while true:
    status = try: client.fetchTaskReport(id).status
             except CatchableError as error: "unreadable (" & error.msg & ")"
    let (count, event) = client.newestEvent(id)
    total = count
    newest = if event.isNil: "none" else: $event
    if status.isFinal and not event.isNil and
        event{"type"}.getStr() == "status" and
        event{"status"}.getStr().isFinal:
      return true
    if getMonoTime() >= deadline: break
    sleep(100)
  checkpoint("session " & id & " did not end within " & $seconds &
    " s: its report says " & status & ", its history holds " & $total &
    " events, the newest " & newest)
  false

proc waitForSettled*(client: HarborClient; id: string; quietMs = 1000;
                     seconds = 60): bool =
  ## Until session `id` has ended (`waitForEnd`) and its history has stopped
  ## growing: its `total_count` unchanged for `quietMs`. The server still
  ## writes events after a session's first final status (`ah` 0.6.17 wrote a
  ## failed session's `status: failed` three times, the last about 96 ms
  ## after the first, measured 2026-11-29), so a case that reads a session's
  ## count, or follows it, "once it has ended" reads it here. False, with a
  ## `checkpoint`, if it does not settle within `seconds`.
  if not client.waitForEnd(id, seconds): return false
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  var last = client.newestEvent(id).total
  var quietSince = getMonoTime()
  while getMonoTime() < deadline:
    sleep(100)
    let now = client.newestEvent(id).total
    if now != last:
      last = now
      quietSince = getMonoTime()
    elif getMonoTime() - quietSince >= initDuration(milliseconds = quietMs):
      return true
  checkpoint("session " & id & " did not settle within " & $seconds &
    " s: its history kept growing, at " & $last & " events")
  false
