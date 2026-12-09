## The session strip in its opened-only mode, the product's rule (operator
## decision, 2026-11-26): a session gets a tab only when the operator opens
## it; every other listed session waits in the session list, the switcher
## tabs are opened from.
##
## No mocks: the strip loads through `SnapshotDataSource` (a state source
## serving a listing built here) and receives lifecycle frames through its
## own `applyFleetFrame`, the entry point a source's subscription calls. The
## same rule against a live server is in `test_live_source.nim`.
##
## Checks sit outside the reactive roots: a `check` inside a closure records
## its failure in a global and the case still reports OK.

import std/[sequtils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels

const Now = 1_800_000_000_000'i64

proc fleet(ids: varargs[string]): FleetSnapshot =
  result = FleetSnapshot(capturedAtMs: Now)
  for i, id in ids:
    result.sessions.add FleetSession(id: id, status: fsRunning,
      createdAtMs: Now - 1000 + i)

proc created(id: string): FleetFrame =
  lifecycleFrame(LifecycleFrame(event: "lifecycle", kind: "session_created",
    sessionId: id, status: "queued"), Now)

proc removed(id: string): FleetFrame =
  lifecycleFrame(LifecycleFrame(event: "lifecycle", kind: "session_removed",
    sessionId: id), Now)

type Seen = object
  tabs, listed: seq[string]
  active: string

proc seen(vm: SessionTabStripVM): Seen =
  Seen(tabs: vm.tabs.mapIt(it.id), listed: vm.listedSessions.mapIt(it.id),
    active: vm.activeId.val)

proc run(snapshot: FleetSnapshot; steps: proc(vm: SessionTabStripVM;
         log: var seq[Seen])): seq[Seen] =
  var log: seq[Seen]
  createRoot proc(disposeRoot: proc()) =
    let vm = newSessionTabStripVM(newSnapshotDataSource(snapshot),
      tabs = tsOpenedOnly)
    vm.load()
    log.add vm.seen
    steps(vm, log)
    vm.dispose()
    disposeRoot()
  log

suite "opened-only session strip":
  test "listed sessions wait in the list, with no tab and none active":
    let log = run(fleet("a", "b", "c")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard
    check log[0].tabs.len == 0
    check log[0].listed == @["a", "b", "c"]
    check log[0].active == ""

  test "the list shows the sessions needing input, then the running ones, then the rest, each in launch order":
    # CTF-M3 slice 3d: live-first ordering of the session list.
    var snapshot = FleetSnapshot(capturedAtMs: Now)
    proc add(id: string; status: FleetStatus; awaiting = false) =
      snapshot.sessions.add FleetSession(id: id, status: status,
        awaitingInput: awaiting, createdAtMs: Now - 1000 + snapshot.sessions.len)
    add("ended", fsCompleted)
    add("busy-1", fsRunning)
    add("asking", fsRunning, awaiting = true)
    add("done", fsFailed)
    add("busy-2", fsRunning)
    add("paused", fsPaused)
    let log = run(snapshot) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard vm.openSession("busy-2")
      log.add vm.seen
    check log[0].listed == @["asking", "paused", "busy-1", "busy-2", "ended", "done"]
    # An opened session leaves the list; the others keep their places.
    check log[1].listed == @["asking", "paused", "busy-1", "ended", "done"]

  test "opening moves a session from the list to the strip and activates it":
    var opened: seq[bool]
    let log = run(fleet("a", "b", "c")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      opened.add vm.openSession("b")
      log.add vm.seen
      opened.add vm.openSession("a")
      log.add vm.seen
      opened.add vm.openSession("b")       # already open: activates it only
      log.add vm.seen
      opened.add vm.openSession("missing") # not listed
      log.add vm.seen
    check opened == @[true, true, false, false]
    check log[1].tabs == @["b"]
    check log[1].listed == @["a", "c"]
    check log[1].active == "b"
    # Tabs stay in the order they were opened.
    check log[2].tabs == @["b", "a"]
    check log[2].listed == @["c"]
    check log[2].active == "a"
    check log[3].tabs == @["b", "a"]
    check log[3].active == "b"
    check log[4] == log[3]

  test "closing returns the session to the list and stops nothing":
    let log = run(fleet("a", "b", "c")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard vm.openSession("a")
      discard vm.openSession("b")
      discard vm.close("b")
      log.add vm.seen
      discard vm.close("a")
      log.add vm.seen
    check log[1].tabs == @["a"]
    check log[1].active == "a"
    # Back in the list at its launch place.
    check log[1].listed == @["b", "c"]
    check log[2].tabs.len == 0
    check log[2].active == ""
    check log[2].listed == @["a", "b", "c"]

  test "a new session joins the list, not the strip":
    let log = run(fleet("a")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard vm.openSession("a")
      discard vm.applyFleetFrame(created("n"))
      log.add vm.seen
    check log[1].tabs == @["a"]
    check log[1].listed == @["n"]
    check log[1].active == "a"

  test "a removed session leaves whichever it was in":
    let log = run(fleet("a", "b", "c")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard vm.openSession("a")
      discard vm.openSession("b")
      discard vm.applyFleetFrame(removed("b"))   # open and active
      log.add vm.seen
      discard vm.applyFleetFrame(removed("c"))   # only listed
      log.add vm.seen
    check log[1].tabs == @["a"]
    check log[1].active == "a"
    check log[1].listed == @["c"]
    check log[2].tabs == @["a"]
    check log[2].listed.len == 0

  test "a session is never both a tab and in the list":
    let log = run(fleet("a", "b", "c", "d")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard vm.openSession("c")
      discard vm.openSession("a")
      discard vm.applyFleetFrame(created("e"))
      discard vm.close("c")
      discard vm.openSession("e")
      log.add vm.seen
    let last = log[^1]
    for id in last.tabs: check id notin last.listed
    check (last.tabs & last.listed).len == 5

  test "the opened tabs survive a source reset":
    let log = run(fleet("a", "b")) do (vm: SessionTabStripVM; log: var seq[Seen]):
      discard vm.openSession("b")
      vm.restart()
      log.add vm.seen
    check log[1].tabs == @["b"]
    check log[1].listed == @["a"]

  test "a reset keeps the list's last entries until the reloaded listing answers":
    # Operator decision 20 (a), 2026-12-09: the top-bar item (a host shows
    # `listedSessions.len`) and the list it opens keep their last entries
    # through a reset's reload instead of going empty; the reloaded listing
    # then replaces them.
    var duringReload, afterReload: Seen
    createRoot proc(disposeRoot: proc()) =
      let source = newStandInDataSource(standInSourceParams(
        snapshot = fleet("a", "b"), holding = {slFleet}))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      source.heldFleet[0](success(fleet("a", "b")))
      discard vm.openSession("b")
      vm.restart()                         # the reload is held
      duringReload = vm.seen
      source.heldFleet[1](success(fleet("a", "b", "c")))
      afterReload = vm.seen
      vm.dispose()
      disposeRoot()
    check duringReload.tabs == @["b"]
    check duringReload.listed == @["a"]
    check afterReload.tabs == @["b"]
    check afterReload.listed == @["a", "c"]

  test "an opened tab the listing no longer holds survives the frames that follow":
    # A reset reloads the listing, which holds only the server's newest
    # sessions: an opened session older than those is not in it. The tab
    # stays until the server removes the session; a frame about another
    # session (here, one created) changes nothing about it.
    var after: Seen
    var removedAfter: Seen
    createRoot proc(disposeRoot: proc()) =
      let source = newSnapshotDataSource(fleet("a", "b"))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      discard vm.openSession("a")
      source.snapshot = fleet("b")        # "a" is no longer listed
      vm.restart()
      discard vm.applyFleetFrame(created("c"))
      after = vm.seen
      discard vm.applyFleetFrame(removed("a"))
      removedAfter = vm.seen
      vm.dispose()
      disposeRoot()
    check after.tabs == @["a"]
    check "a" notin after.listed
    check removedAfter.tabs.len == 0

  test "the list says when it holds only the newest part of the fleet":
    var notes: seq[string]
    var fleetOf3 = fleet("a", "b", "c")
    fleetOf3.total = 10                    # the server has 10; 3 were read
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTabStripVM(newSnapshotDataSource(fleetOf3),
        tabs = tsOpenedOnly)
      vm.load()
      notes.add vm.partialListingNote
      discard vm.applyFleetFrame(created("n"))      # one more on the server
      notes.add vm.partialListingNote
      discard vm.applyFleetFrame(removed("a"))
      notes.add vm.partialListingNote
      vm.dispose()
      disposeRoot()
    var whole: string
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTabStripVM(newSnapshotDataSource(fleet("a", "b")),
        tabs = tsOpenedOnly)
      vm.load()
      whole = vm.partialListingNote
      vm.dispose()
      disposeRoot()
    check notes == @["showing newest 3 of 10", "showing newest 4 of 11",
                     "showing newest 3 of 10"]
    check whole == ""

  test "the default mode still shows every listed session as a tab":
    var tabs, listed: seq[string]
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionTabStripVM(newSnapshotDataSource(fleet("a", "b")))
      vm.load()
      tabs = vm.tabs.mapIt(it.id)
      listed = vm.listedSessions.mapIt(it.id)
      vm.dispose()
      disposeRoot()
    check tabs == @["a", "b"]
    check listed.len == 0
