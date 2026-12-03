## One session's activity, live: `SessionTimelineVM` over `LiveDataSource`
## against a real, private Agent Harbor server (CTF-M3, the activity pane of
## an opened Agent Harbor tab).
##
## No mocks: each case starts `ah server start` through nim-agent-harbor's
## `testing/real_server` (fresh state, loopback, its own API key), creates
## probe sessions through the client a front-end uses, and reads them through
## the source. The source's streams run on its worker threads; the test is
## the host and calls `pump()`, as a UI loop does.
##
## What the source must give the timeline: the session's events as the
## server sends them (`loadSessionEvents`, the stream's replay of the
## session, counted against the history's `total_count`), then each later
## event once (`ffEvent` frames, numbered by their place in the session), and
## nothing more for a session it was told to stop following
## (`unfollowSession`). The check that no event is lost or doubled compares
## the timeline followed live with one loaded after the session ended: the
## two must draw the same lines, as many times each. Not in the same order:
## the server sends a running session's events in the order they happen and
## replays an ended one's by timestamp, and a probe session has an event
## stamped in whole seconds that the replay puts first (measured against
## `ah` 0.6.17, 2026-11-28).
##
## Checks sit outside the reactive roots on purpose: a `check` inside a
## closure records its failure in a global and the case still reports OK, so
## each case collects what it saw and asserts afterwards.
##
## One test double: the last case runs against `support/fake_session_server`
## (each route in the shape a real `ah` 0.6.17 answered), because it needs a
## session in a final state that leaves it, which only a resumed session
## does, and no probe session can be resumed (its task fails before its
## agent starts).
##
## When no `ah` binary is available every case fails with the reason printed:
## a skipped suite would read as a pass. Native only.

import std/[algorithm, json, monotimes, os, sequtils, strutils, times, unittest]
import isonim/core/[owner, signals]
import nim_everywhere
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import nim_agents_isonim_viewmodels/agent_harbor/session_events
import ./support/[fake_session_server, session_end]

const apiKey = "viewmodels-live-activity-key"

proc pumpUntil(source: LiveDataSource; done: proc(): bool;
               seconds = 30): bool =
  ## Pumps as a UI loop would until `done` holds or the deadline passes.
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard source.pump()
    if done(): return true
    sleep(20)
  false

proc settle(source: LiveDataSource; ms: int) =
  ## Keeps pumping for `ms`, so late deliveries would show.
  let deadline = getMonoTime() + initDuration(milliseconds = ms)
  while getMonoTime() < deadline:
    discard source.pump()
    sleep(20)

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir)) == 0
  doAssert execShellCmd("git -C " & quoteShell(dir) &
    " -c user.name=live -c user.email=live@example.invalid" &
    " commit -q --allow-empty -m init") == 0

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc createSession(server: RealServer; prompt: string): string =
  ## Creates a probe session through an independent blocking client and
  ## returns its id.
  let repoDir = server.root / "repo"
  if not dirExists(repoDir): gitRepo(repoDir)
  let created = server.creator.createTask(probeTask(repoDir, prompt))
  doAssert created.sessionIds.len == 1
  created.sessionIds[0]

proc historyCount(server: RealServer; id: string): int =
  server.creator.readEventHistoryJson(id, limit = 1)["total_count"].getInt()

proc waitForEnd(server: RealServer; id: string): bool =
  ## Until the server says the session ended (`support/session_end`): a
  ## probe session ends at its workspace or agent start, after seconds of
  ## quiet history on a loaded host.
  server.creator.waitForEnd(id)

proc waitForSettled(server: RealServer; id: string): bool =
  ## Until the session ended and its history stopped growing
  ## (`support/session_end`): the server still writes a failed session's
  ## terminal status after its first one, so a case that compares counts
  ## with the session's history reads them once it has settled.
  server.creator.waitForSettled(id)

proc texts(vm: SessionTimelineVM): seq[string] =
  ## Every line the timeline draws with every group and item open.
  vm.expandAll()
  for line in vm.lines: result.add line.text

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    fail()
  else:
    body

suite "SessionTimelineVM over LiveDataSource":
  test "a session loaded after its end shows its events":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("ended probe")
      require server.waitForEnd(id)
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      var state = asIdle
      var empty = true
      var lines: seq[string]
      var following = false
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        source.settle(500)
        state = vm.state.val
        empty = vm.isEmpty
        lines = vm.texts
        following = source.following(id)
        vm.dispose()
        disposeRoot()
      check state == asReady
      check not empty
      check lines.len > 0
      check following

  test "a session followed from its start draws what a load after its end draws":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      # A session created and opened at once: most of its events arrive
      # after the load, through the stream.
      let id = server.createSession("live probe")
      var liveLines, laterLines: seq[string]
      var liveState, laterState = asIdle
      var ended = false
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        ended = server.waitForEnd(id)
        source.settle(1000)
        liveState = vm.state.val
        liveLines = vm.texts
        vm.dispose()
        disposeRoot()
      source.unfollowSession(id)
      let fresh = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: fresh.close()
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(fresh, id)
        vm.load()
        discard fresh.pumpUntil(proc(): bool = vm.state.val != asLoading)
        fresh.settle(500)
        laterState = vm.state.val
        laterLines = vm.texts
        vm.dispose()
        disposeRoot()
      require ended
      check liveState == asReady
      check laterState == asReady
      check liveLines.len > 0
      check liveLines.len == laterLines.len
      check liveLines.sorted == laterLines.sorted

  test "a session no longer followed gets nothing more":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      let id = server.createSession("unfollowed probe")
      # The session's own events, counted as the source delivers them; its
      # lifecycle frames come from the fleet's feed, which the source keeps
      # following, so they are not counted.
      var eventsAfterUnfollow = 0
      var unfollowed = false
      var followingBefore, followingAfter: bool
      var ended = false
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        let counting = source.subscribeFleetFrames(proc(
            answer: DataResult[FleetFrame]): ProgressDelivery =
          if unfollowed and answer.ok and answer.value.kind == ffEvent and
              answer.value.sessionId == id:
            inc eventsAfterUnfollow
          pdUnchanged)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        followingBefore = source.following(id)
        source.unfollowSession(id)
        unfollowed = true
        followingAfter = source.following(id)
        ended = server.waitForEnd(id)
        source.settle(1000)
        counting.cancel()
        vm.dispose()
        disposeRoot()
      require ended
      check followingBefore
      check not followingAfter
      check eventsAfterUnfollow == 0

  test "a session followed again before the host took the old follow's messages gets each event once":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("followed again probe")
      require server.waitForSettled(id)
      let total = server.historyCount(id)
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      var firstAnswered = false
      var answered = false
      var held = -1
      var liveFrames = 0
      let counting = source.subscribeFleetFrames(proc(
          answer: DataResult[FleetFrame]): ProgressDelivery =
        if answer.ok and answer.value.kind == ffEvent and
            answer.value.sessionId == id:
          inc liveFrames
        pdUnchanged)
      defer: counting.cancel()
      source.loadSessionEvents(id, proc(answer: DataResult[SessionEventHistory]) =
        firstAnswered = true)
      # Not pumped: the first follow's worker reads the whole session into
      # the channel, and the session is unfollowed and loaded again before
      # the host takes any of it.
      sleep(1500)
      source.unfollowSession(id)
      source.loadSessionEvents(id, proc(answer: DataResult[SessionEventHistory]) =
        answered = true
        if answer.ok: held = answer.value.events.len)
      discard source.pumpUntil(proc(): bool = answered)
      source.settle(1000)
      check total > 0
      check answered
      check not firstAnswered
      check held == total
      check liveFrames == 0

  test "a session the server does not know cannot be loaded, never empty":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      var state = asIdle
      var unresolvable = ""
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, "no-such-session")
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        state = vm.state.val
        unresolvable = vm.unresolvable.val
        vm.dispose()
        disposeRoot()
      check state == asError
      check unresolvable.len > 0
      check not source.following("no-such-session")

  test "a refused history is an error that names the refusal":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("refused probe")
      let source = newLiveDataSource(server.baseUrl)   # no credentials
      defer: source.close()
      var state = asIdle
      var error = ""
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        state = vm.state.val
        error = vm.error.val
        vm.dispose()
        disposeRoot()
      check state == asError
      check "401" in error

suite "SessionTimelineVM over LiveDataSource: drops, resets and ended sessions":
  # Interim, until Agent Harbor's session stream can be resumed (its live
  # frames carry no id after the first, and it replays a session in another
  # order than it sent it live): a reconnect reads the session's count again.
  # Unchanged, the frames already read are skipped and nothing resets;
  # changed, the session is read again and only its own views reset.
  #
  # The two drop cases follow an ENDED session live (`followEnded`), the one
  # test seam here: a probe session ends within a second, and only a
  # followed stream can drop. Following an ended session live is otherwise
  # what the source does not do (the third case).

  test "a drop on an unchanged session resets nothing and doubles nothing":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("unchanged drop probe")
      require server.waitForSettled(id)
      # An ended session's stream stays open and silent: the short read
      # deadline drops it, again and again.
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey),
        readTimeoutMs = 1000, minBackoffMs = 300, maxBackoffMs = 300,
        followEnded = true)
      defer: source.close()
      var sessionResets, sourceResets = 0
      var before, after: seq[string]
      var reconnected = false
      createRoot proc(disposeRoot: proc()) =
        let mine = source.subscribeSessionResets(id, proc(
            answer: DataResult[StreamReset]): ProgressDelivery =
          inc sessionResets
          pdUnchanged)
        let all = source.subscribeResets(proc(
            answer: DataResult[StreamReset]): ProgressDelivery =
          if answer.ok and SessionStreamResetReason in answer.value.reason:
            inc sourceResets
          pdUnchanged)
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
        before = vm.texts
        reconnected = source.pumpUntil(proc(): bool =
          source.sessionConnections(id) >= 3, seconds = 20)
        source.settle(500)
        after = vm.texts
        mine.cancel()
        all.cancel()
        vm.dispose()
        disposeRoot()
      check before.len > 0
      check reconnected
      check sessionResets == 0
      check sourceResets == 0
      check after == before

  test "a drop during activity resets only that session's timeline":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let quiet = server.createSession("quiet probe")
      require server.waitForSettled(quiet)
      # A read deadline shorter than the probe's gaps between events: its
      # stream drops while events still arrive, and the count changes.
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey),
        readTimeoutMs = 150, minBackoffMs = 200, maxBackoffMs = 200,
        followEnded = true)
      defer: source.close()
      var activeResets, quietResets, sourceResets = 0
      var quietRestarted = false
      var liveLines: seq[string]
      var active = ""
      var activeEnded = false
      createRoot proc(disposeRoot: proc()) =
        let quietVm = newSessionTimelineVM(source, quiet)
        quietVm.load()
        discard source.pumpUntil(proc(): bool = quietVm.state.val == asReady)
        let quietBefore = quietVm.texts
        active = server.createSession("active probe")
        let a = source.subscribeSessionResets(active, proc(
            answer: DataResult[StreamReset]): ProgressDelivery =
          inc activeResets
          pdUnchanged)
        let q = source.subscribeSessionResets(quiet, proc(
            answer: DataResult[StreamReset]): ProgressDelivery =
          inc quietResets
          pdUnchanged)
        let all = source.subscribeResets(proc(
            answer: DataResult[StreamReset]): ProgressDelivery =
          if answer.ok and SessionStreamResetReason in answer.value.reason:
            inc sourceResets
          pdUnchanged)
        let vm = newSessionTimelineVM(source, active)
        vm.load()
        activeEnded = server.waitForEnd(active)
        source.settle(1500)
        discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
        liveLines = vm.texts
        quietRestarted = quietVm.texts != quietBefore
        a.cancel()
        q.cancel()
        all.cancel()
        vm.dispose()
        quietVm.dispose()
        disposeRoot()
      let fresh = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: fresh.close()
      var laterLines: seq[string]
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(fresh, active)
        vm.load()
        discard fresh.pumpUntil(proc(): bool = vm.state.val != asLoading)
        laterLines = vm.texts
        vm.dispose()
        disposeRoot()
      require activeEnded
      check activeResets >= 1
      check quietResets == 0
      check sourceResets == 0
      check not quietRestarted
      check liveLines.len > 0
      check liveLines.sorted == laterLines.sorted

  test "an ended session is read once and opens no stream":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("ended probe, read once")
      require server.waitForEnd(id)
      # A one-second settle window: the session is read once, its last
      # events are awaited for a second, and the stream is closed before the
      # connections are counted.
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey),
                                     finalSettleMs = 1_000)
      defer: source.close()
      var lines: seq[string]
      var ready, live = false
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        ready = source.pumpUntil(proc(): bool = vm.state.val == asReady)
        source.settle(1500)
        lines = vm.texts
        live = source.followedLive(id)
        vm.dispose()
        disposeRoot()
      check ready
      check lines.len > 0
      check source.following(id)
      check not live
      check source.sessionConnections(id) == 0

suite "SessionTimelineVM over LiveDataSource: a session loaded the moment it ends":
  # The server writes a session's terminal status more than once, the last
  # about 96 ms after the first (measured 2026-11-29); loaded as the first
  # lands, the session's last events still reach its timeline (the source's
  # settle window, `DefaultFinalSettleMs`).
  test "a session loaded the moment it ends draws what a load after it settled draws":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("loaded as it ends")
      require server.waitForEnd(id)
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      var atEnd: seq[string]
      var ready = false
      var connections = -1
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        ready = source.pumpUntil(proc(): bool = vm.state.val == asReady)
        source.settle(DefaultFinalSettleMs + 1_500)
        atEnd = vm.texts
        connections = source.sessionConnections(id)
        vm.dispose()
        disposeRoot()
      let fresh = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: fresh.close()
      var later: seq[string]
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(fresh, id)
        vm.load()
        discard fresh.pumpUntil(proc(): bool = vm.state.val == asReady)
        fresh.settle(DefaultFinalSettleMs + 1_500)
        later = vm.texts
        vm.dispose()
        disposeRoot()
      check ready
      check atEnd.len > 0
      check atEnd.sorted == later.sorted
      check connections == 0

suite "SessionTimelineVM over LiveDataSource: a final session comes back (fake server)":
  test "a session read once in a final state is followed live when it leaves it":
    # A minute ago: an ended session, past its settle window.
    let base = int64(epochTime() * 1000) - 60_000
    proc stamped(i: int; event: JsonNode): JsonNode =
      result = event.copy
      result["timestamp"] = %(base + i * 1000)
    let fake = startFakeSession("completed", @[
      stamped(1, statusEvent("running")),
      stamped(2, userInput("Add jitter to the upload client.")),
      stamped(3, statusEvent("completed"))])
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: source.close()
    var before, after: seq[string]
    var liveBefore, liveAfter, streamOpened, newLineDrawn = false
    var streamsBefore, resets = 0
    createRoot proc(disposeRoot: proc()) =
      let mine = source.subscribeSessionResets(SessionId, proc(
          answer: DataResult[StreamReset]): ProgressDelivery =
        inc resets
        pdUnchanged)
      let vm = newSessionTimelineVM(source, SessionId)
      vm.load()
      discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
      source.settle(300)
      before = vm.texts
      liveBefore = source.followedLive(SessionId)
      streamsBefore = streamsOpened()
      setStatus("running")
      liveAfter = source.pumpUntil(proc(): bool = source.followedLive(SessionId))
      # The new event only once its stream is open: the restarted worker has
      # read the count then, and finds it unchanged.
      streamOpened = source.pumpUntil(proc(): bool = streamsOpened() >= 1)
      source.settle(300)
      appendEvent(stamped(4, userInput("Resumed: retry the slow uploads too.")))
      newLineDrawn = source.pumpUntil(proc(): bool =
        vm.texts.anyIt("Resumed" in it))
      source.settle(500)
      after = vm.texts
      mine.cancel()
      vm.dispose()
      disposeRoot()
    let fresh = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: fresh.close()
    var later: seq[string]
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTimelineVM(fresh, SessionId)
      vm.load()
      discard fresh.pumpUntil(proc(): bool = vm.state.val == asReady)
      fresh.settle(500)
      later = vm.texts
      vm.dispose()
      disposeRoot()
    check before.len > 0
    check not liveBefore
    check streamsBefore == 0
    check liveAfter
    check streamOpened
    check newLineDrawn
    check resets == 0
    check after.filterIt("Resumed" in it).len == 1
    check after.sorted == later.sorted

suite "SessionTimelineVM over LiveDataSource: a final session's last events (fake server)":
  # A real server writes a session's terminal status more than once, the
  # last about 96 ms after the first (`ah` 0.6.17, measured 2026-11-29); a
  # read of the session's history between them misses the last one. The fake
  # writes it right after the history read, every time.
  proc stampedAt(at: int64; event: JsonNode): JsonNode =
    result = event.copy
    result["timestamp"] = %at

  test "a terminal event written after the history was read still reaches the timeline":
    let now = int64(epochTime() * 1000)
    let fake = startFakeSession("failed", @[
      stampedAt(now - 300, statusEvent("running")),
      stampedAt(now - 200, userInput("Add jitter to the upload client.")),
      stampedAt(now - 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    appendAfterHistoryRead(stampedAt(now, statusEvent("failed", "retried: still failing")))
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000,
                                   finalSettleMs = 1_500)
    defer: source.close()
    var drawn = false
    var lines: seq[string]
    var connectionsAfter = -1
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTimelineVM(source, SessionId)
      vm.load()
      discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
      drawn = source.pumpUntil(proc(): bool = vm.texts.anyIt("still failing" in it))
      source.settle(2_500)
      lines = vm.texts
      connectionsAfter = source.sessionConnections(SessionId)
      vm.dispose()
      disposeRoot()
    check drawn
    check lines.filterIt("still failing" in it).len == 1
    check connectionsAfter == 0

  test "an ended session past its settle window opens no stream; its count read again finds a late event":
    let old = int64(epochTime() * 1000) - 60_000
    let fake = startFakeSession("failed", @[
      stampedAt(old, statusEvent("running")),
      stampedAt(old + 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    appendAfterHistoryRead(stampedAt(old + 200, statusEvent("failed", "late: still failing")))
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000,
                                   finalSettleMs = 1_500)
    defer: source.close()
    var drawn = false
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTimelineVM(source, SessionId)
      vm.load()
      discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
      drawn = source.pumpUntil(proc(): bool = vm.texts.anyIt("late: still failing" in it))
      source.settle(500)
      vm.dispose()
      disposeRoot()
    check drawn
    check streamsOpened() == 0

  test "an event written during the settle window reaches the timeline through the stream, before the window ends":
    let now = int64(epochTime() * 1000)
    let fake = startFakeSession("failed", @[
      stampedAt(now - 200, statusEvent("running")),
      stampedAt(now - 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000,
                                   finalSettleMs = 3_000)
    defer: source.close()
    var drawnLive = false
    var streams = 0
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTimelineVM(source, SessionId)
      vm.load()
      discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
      discard source.pumpUntil(proc(): bool = streamsOpened() >= 1, seconds = 2)
      appendEvent(stampedAt(int64(epochTime() * 1000),
                            statusEvent("failed", "during the window")))
      # Well before the window ends (3 s after the newest event): only the
      # stream can have brought it.
      drawnLive = source.pumpUntil(proc(): bool =
        vm.texts.anyIt("during the window" in it), seconds = 1)
      streams = streamsOpened()
      source.settle(3_500)
      vm.dispose()
      disposeRoot()
    check streams == 1
    check drawnLive

  test "an event written between the count read and the history read reaches the timeline":
    # The history then holds more events than the count said: read again,
    # not replayed up to the stale count.
    let old = int64(epochTime() * 1000) - 60_000
    let fake = startFakeSession("failed", @[
      stampedAt(old, statusEvent("running")),
      stampedAt(old + 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    appendAfterCountRead(stampedAt(old + 200, statusEvent("failed", "between: still failing")))
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000,
                                   finalSettleMs = 1_500)
    defer: source.close()
    var drawn = false
    var lines: seq[string]
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTimelineVM(source, SessionId)
      vm.load()
      discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
      drawn = source.pumpUntil(proc(): bool =
        vm.texts.anyIt("between: still failing" in it), seconds = 5)
      source.settle(500)
      lines = vm.texts
      vm.dispose()
      disposeRoot()
    check drawn
    check lines.filterIt("between: still failing" in it).len == 1
    check streamsOpened() == 0

suite "SessionTimelineVM over LiveDataSource: the connection badge (fake server)":
  test "the badge follows the session's follow: read once in a final state, then live again":
    # The fake server, for the reason the header gives: only a session in a
    # final state that leaves it shows every state of a follow.
    let base = int64(epochTime() * 1000) - 60_000
    proc stamped(i: int; event: JsonNode): JsonNode =
      result = event.copy
      result["timestamp"] = %(base + i * 1000)
    let fake = startFakeSession("completed", @[
      stamped(1, statusEvent("running")),
      stamped(2, statusEvent("completed"))])
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: source.close()
    var badges: seq[string]
    var readOnce, connectedAgain = false
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTimelineVM(source, SessionId)
      createEffect proc() =
        badges.add vm.connection.val
      vm.load()
      readOnce = source.pumpUntil(proc(): bool =
        vm.state.val == asReady and vm.connectionState.val == scDisconnected)
      setStatus("running")
      connectedAgain = source.pumpUntil(proc(): bool =
        vm.connectionState.val == scConnected)
      vm.dispose()
      disposeRoot()
    source.close()
    check readOnce
    check connectedAgain
    # Not followed, asked, read once; then followed again until its stream
    # delivered.
    check badges.len >= 5
    check badges[0 .. 3] == @["Disconnected", "Connecting", "Disconnected",
                              "Reconnecting"]
    check badges[^1] == "Connected"
    check source.sessionConnection(SessionId) == scDisconnected
