## `FleetListing`: one source's session listing, read by every surface a host
## composes over that source -- the session tab strip (`SessionTabStripVM`),
## the initiative tab bar (`InitiativeTabStripVM`), the fleet list
## (`FleetSnapshotVM`) and the Initiatives panel (`InitiativesVM`, and through
## it the control center's waiting list) -- so the source is asked for the
## listing once per change of the listing, not once per surface.
##
## The listing owns, for its source: the listing's load (`loadFleet`, an
## async value, `source_loads.nim`), the fleet-frame, resume and reset
## subscriptions (`feeds`), and its readers. It hands every reader each
## answer, failure, frame and resume as it comes. It keeps no fold of the
## sessions: each surface folds them into its own copy and shows its own
## slice, because the surfaces fold differently (the fleet list keeps
## activity digests) and two of them change their copy on the reader's
## actions (a closed tab, a moved one), which must not reach the others.
##
## **When the source is asked.**
##
## 1. A listing never asked asks at its first reader's load.
## 2. A reader's first load joins the latest round: a load still out (the
##    reader is shown its answer when it comes), an answer no frame or
##    resume has followed since (shown at once) or a failure (shown as its
##    failure).
## 3. A reader's first load asks again when a frame or resume has followed
##    the latest answer: that answer no longer describes the listing, and
##    the reader did not see those events.
## 4. A reader's later load (a reload, a retry, a `restart`) asks again,
##    replacing a load still out; every reader takes its answer.
## 5. A source's reset makes every reader start over, then the listing asks
##    once.
## 6. `reload` asks again, for a host.
##
## So surfaces that load together ask once, in any order, whether the source
## answers at once or later. A surface made over a source alone is a
## listing's only reader, and rules 1 and 4 are what it always did.
##
## **Owner and lifetime.** A surface made over a source makes its own listing
## in its own reactive root, and the listing ends with it. A listing made by
## a host (`newFleetListing`) is the host's: made under an owner it ends with
## that owner, made with none it lives until `dispose`; a surface never ends
## a listing it was given, and a host ends it after the surfaces that read
## it. A listing that has ended asks nothing and delivers nothing; its
## readers keep what they last showed. Not the last reader's: a listing that
## ended when its last reader left would end under a host that replaces a
## surface (disposes the fleet list, then makes another), dropping its
## subscriptions in between.
##
## **What it holds.** One `ListingReader` per surface that has loaded and is
## not disposed: the surface leaves (`leave`) in its root's cleanup, so the
## listing never keeps a disposed surface's hooks, nor what they refer to.
## Each hook runs under its surface's owner (`runWithOwner`), whoever
## delivers it, so whatever it creates belongs to the surface, not to the
## listing.

import std/options
import isonim/core/[signals, computation, owner, graph, batch]
import isonim/viewmodel
import ./data_source
import ./source_feed
import ./source_loads

export data_source, source_feed, source_loads, viewmodel

type
  ListingReader* = ref object
    ## One surface reading a listing: what it does with each answer,
    ## failure, frame, resume and reset, and the readiness element an answer
    ## it is shown records. Made by the surface (`newListingReader`), in a
    ## procedure of its own so the hooks' closures hold only the surface.
    owner: OwnerBase
      ## The surface's owner: every hook runs under it.
    answered: proc(snapshot: FleetSnapshot)
    failed: proc(error: string)
    frame: proc(frame: FleetFrame): bool
    resumed: proc(event: ResumeEvent): bool
      ## nil: the surface does not apply resumes.
    reset: proc()
      ## Starts the surface over after a source's reset, everything but the
      ## listing (its data dropped, its readiness and its other loads
      ## started again); the listing then asks once for all its readers.
    marks: ReadinessMarks
    element: string
    loads: int
      ## The surface's loads so far: its first joins, a later one asks again.
    left: bool

  FleetListing* = ref object of ViewModel
    source: AgentHarborDataSource
    asked: Signal[bool]
      ## True from the first ask: the load's question.
    value: AsyncValue[FleetSnapshot]
      ## The listing's load.
    last: FleetSnapshot
      ## The latest answer, for a reader that joins after it.
    current: bool
      ## `last` still describes the listing: answered, and no frame or
      ## resume since.
    readers: seq[ListingReader]
    feeds: SourceFeeds
    ended: bool

proc newListingReader*(answered: proc(snapshot: FleetSnapshot);
                       failed: proc(error: string);
                       frame: proc(frame: FleetFrame): bool;
                       resumed: proc(event: ResumeEvent): bool;
                       reset: proc();
                       marks: ReadinessMarks; element: string): ListingReader =
  ## A reader for the surface whose root is current: its hooks will run
  ## under that owner. `resumed` may be nil (resumes are not applied).
  ListingReader(owner: getOwner(), answered: answered, failed: failed,
                frame: frame, resumed: resumed, reset: reset, marks: marks,
                element: element)

proc readersNow(listing: FleetListing): seq[ListingReader] =
  ## A copy: a hook may make a reader leave while the others are called.
  listing.readers

proc deliverAnswer(reader: ListingReader; snapshot: FleetSnapshot) =
  if reader.left: return
  let hook = reader.answered
  runWithOwner(reader.owner, proc() = hook(snapshot))
  # The hook may have disposed its own surface (a host reacting to the
  # answer): a surface that left records nothing more.
  if reader.marks != nil and not reader.left:
    reader.marks.markComplete(reader.element)

proc deliverFailure(reader: ListingReader; error: string) =
  if reader.left or reader.failed.isNil: return
  let hook = reader.failed
  runWithOwner(reader.owner, proc() = hook(error))

proc newFleetListing*(source: AgentHarborDataSource): FleetListing =
  ## The listing of `source`, with no reader yet. Nothing is asked until a
  ## reader loads (or `reload`). Made under an owner, it ends with it;
  ## otherwise with `dispose`.
  withViewModel proc(dispose: proc()): FleetListing =
    let feeds = newSourceFeeds()
    let listing = FleetListing(source: source, asked: createSignal(false),
                               feeds: feeds)
    let target = listing
    onCleanup proc() =
      # Ended: no subscription, no reader kept, nothing asked again.
      target.ended = true
      feeds.close()
      target.readers = @[]
    listing.value = createSourceLoad[AgentHarborDataSource, FleetSnapshot](
      proc(): Option[AgentHarborDataSource] =
        if target.asked.val: some(target.source) else: none(AgentHarborDataSource),
      proc(source: AgentHarborDataSource; done: FleetCallback) =
        source.loadFleet(done),
      proc(source: AgentHarborDataSource; snapshot: FleetSnapshot) =
        target.last = snapshot
        target.current = true
        for reader in target.readersNow: reader.deliverAnswer(snapshot),
      onFailed = proc(source: AgentHarborDataSource; error: string) =
        target.current = false
        for reader in target.readersNow: reader.deliverFailure(error))
    listing

proc source*(listing: FleetListing): AgentHarborDataSource =
  listing.source

proc state*(listing: FleetListing): AsyncState =
  ## Tracked: the listing's load (`asIdle` before the first ask, `asLoading`
  ## while one is out, a reload too, `asReady`, `asError` with `error`).
  asyncStateOf(listing.value.status)

proc error*(listing: FleetListing): string =
  ## Tracked: why the latest load failed, "" otherwise.
  listing.value.error

proc feeds*(listing: FleetListing): SourceFeeds =
  ## The listing's subscriptions (`frames`, `resumes`, `resets`); a reader's
  ## feeds of those kinds are these (`readerFeeds`).
  listing.feeds

proc readerCount*(listing: FleetListing): int =
  ## The surfaces reading it now: loaded, and not disposed.
  listing.readers.len

proc followsResumes(listing: FleetListing): bool =
  for reader in listing.readers:
    if reader.resumed != nil: return true
  false

proc openResumes(listing: FleetListing) =
  let target = listing
  listing.feeds.resumes.openResumes(listing.source, proc(event: ResumeEvent): bool =
    target.current = false
    result = false
    for reader in target.readersNow:
      if reader.left or reader.resumed.isNil: continue
      let hook = reader.resumed
      var changed = false
      runWithOwner(reader.owner, proc() = changed = hook(event))
      if changed: result = true)

proc restartReaders(listing: FleetListing)

proc ask(listing: FleetListing) =
  ## Subscribes first (replacing earlier subscriptions, so no event falls
  ## between the answer and the subscription), then asks the source,
  ## replacing a load still out.
  if listing.ended: return
  let target = listing
  listing.feeds.frames.openFleetFrames(listing.source, proc(frame: FleetFrame): bool =
    target.current = false
    result = false
    for reader in target.readersNow:
      if reader.left: continue
      let hook = reader.frame
      var changed = false
      runWithOwner(reader.owner, proc() = changed = hook(frame))
      if changed: result = true)
  if listing.followsResumes: listing.openResumes()
  listing.feeds.resets.openResets(listing.source, proc(reset: StreamReset): bool =
    target.restartReaders()
    true)
  listing.current = false
  if untrack(proc(): bool = listing.asked.val):
    listing.value.refresh(pending = true)
  else:
    listing.asked.val = true

proc restartReaders(listing: FleetListing) =
  ## A source's reset: every reader starts over, then one ask for all.
  for reader in listing.readersNow:
    if reader.left: continue
    let hook = reader.reset
    runWithOwner(reader.owner, proc() = hook())
  listing.ask()

proc reload*(listing: FleetListing) =
  ## Asks the source again, replacing a load still out; every reader takes
  ## the answer. Does nothing once the listing has ended.
  listing.ask()

proc join*(listing: FleetListing; reader: ListingReader) =
  ## A reader's load (see the module documentation for when the source is
  ## asked). The reader's own loads and readiness are its own: it has begun
  ## its readiness marks before. Does nothing for a reader that has left or
  ## once the listing has ended.
  if reader.left or listing.ended: return
  inc reader.loads
  if reader notin listing.readers:
    listing.readers.add reader
    if reader.resumed != nil and not listing.feeds.resumes.subscribed and
       untrack(proc(): bool = listing.asked.val):
      listing.openResumes()
  if reader.loads > 1 or not untrack(proc(): bool = listing.asked.val):
    listing.ask()                           # rules 1 and 4
    return
  case untrack(proc(): AsyncStatus = listing.value.status)
  of AsyncStatus.loading, AsyncStatus.pending:
    discard                                 # rule 2: the answer reaches it
  of AsyncStatus.ready:
    if listing.current: reader.deliverAnswer(listing.last)   # rule 2
    else: listing.ask()                     # rule 3
  of AsyncStatus.failed:
    reader.deliverFailure(untrack(proc(): string = listing.value.error))
  of AsyncStatus.idle:
    listing.ask()

proc leave*(listing: FleetListing; reader: ListingReader) =
  ## The surface is disposed: the listing no longer holds it, its hooks or
  ## what they refer to. The listing and its other readers go on.
  reader.left = true
  let at = listing.readers.find(reader)
  if at >= 0: listing.readers.delete(at)

proc readerFeeds*(listing: FleetListing; own: SourceFeeds): SourceFeeds =
  ## A reader's feeds: the listing's frames, resumes and resets, and the
  ## surface's own of every other kind (`own`, which the surface closes in
  ## its cleanup; their frames, resumes and resets stay unused).
  SourceFeeds(frames: listing.feeds.frames, resumes: listing.feeds.resumes,
              resets: listing.feeds.resets, recordings: own.recordings,
              progress: own.progress, sessionResets: own.sessionResets,
              sessionConnection: own.sessionConnection, inbox: own.inbox,
              notices: own.notices)
