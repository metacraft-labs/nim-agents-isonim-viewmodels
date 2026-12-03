## Stand-in sources for the Agent Harbor viewmodels' seams, with answers a
## story or a test holds and gives when it chooses.
##
## A viewmodel here reads through injected seams: the data-source seam
## (`data_source.nim`, every load answered through a callback exactly once,
## possibly inside the call, possibly later, possibly never) and the
## omnibox's input-command seam (`result_sources.nim`). The fixture,
## snapshot, pending and failing sources show a load that answers at once,
## one that never answers and one that fails. None of them shows the
## orders in between: an answer that comes after a newer load was asked,
## after the viewmodel was disposed, inside a batch, or a stream event sent
## right after an answer. Those orders are what a slow or busy server
## produces, and they are where a viewmodel's stale-answer and disposal
## rules live, so stories and tests need a source that stages them on
## demand.
##
## This module is that source, one per seam, parametric in the data it
## serves and the behaviour it prescribes, so a story, a test or a
## consumer's test tunes it with parameters instead of writing a source of
## its own:
##
## - `StandInDataSource` (`newStandInDataSource` over `StandInSourceParams`,
##   built by `standInSourceParams`): a snapshot source (the given listing,
##   plans and session histories; a progress stream that sends what the host
##   sends through `sendProgress`) that can also hold the listing's and the
##   plans' loads (`holding`, answered through `heldFleet` and
##   `heldInitiatives`), fail them (`failing`), have no progress stream at
##   all (`noProgressEvents`), keep every progress callback it was
##   given raw so a delivery past a cancellation can be staged
##   (`keepsProgressCallbacks`, `rawProgressCallbacks`), and send queued
##   progress events right after it answers the plans (`sendAfterPlans`).
##   As a snapshot source, it reports each session's connection state a
##   story or a test sets (`setSessionConnection`), and delivers each change
##   to that session's subscribers.
## - `StandInCommandSource` (`newStandInCommandSource`): the scripted
##   command source with its discovery answers held (`holdsDiscovery`,
##   `heldDiscoveries`) until `answerDiscovery` answers one with the
##   commands listed at that moment, or `failDiscovery` fails it.
##
## Why a stand-in and not the production sources: the live sources answer
## when a server does, so the order of answers cannot be chosen, and the
## prototypes' sources answer at once or never. A held call is the only way
## to have a load still out when the viewmodel asks again or is disposed.
## Everything else a stand-in does is what the snapshot and scripted sources
## do, so its answers have the shapes a real source's have.
##
## A stand-in never sleeps and implements no delay of its own: holding an
## answer is a step a story or a test takes, not a latency, and it never
## reaches a server. A held call never answers on its own.

import std/json
import ./data_source
import ./result_sources

export data_source, result_sources

# ---------------------------------------------------------------------------
# Held calls
# ---------------------------------------------------------------------------

type
  HeldCall[T] = ref object
    done: proc(answer: DataResult[T]) {.closure.}
    answered: bool

  HeldCalls*[T] = object
    ## The calls of one kind of load a stand-in holds, in call order, each
    ## answered by `answer`, `fail` or the callback `h[i]` gives. The seam
    ## answers a call once; answering a held call again stages a source
    ## that breaks that (a duplicate delivery), which a viewmodel has to
    ## tolerate, so it is passed on, not refused.
    calls: seq[HeldCall[T]]

proc hold*[T](held: var HeldCalls[T]; done: proc(answer: DataResult[T]) {.closure.}) =
  ## Keeps `done` as the next call, unanswered.
  held.calls.add HeldCall[T](done: done)

proc settle[T](call: HeldCall[T]; answer: DataResult[T]) =
  call.answered = true
  call.done(answer)

proc len*[T](held: HeldCalls[T]): int =
  ## How many calls were held, answered or not.
  held.calls.len

proc high*[T](held: HeldCalls[T]): int =
  ## The index of the last call held (-1 when none was).
  held.calls.len - 1

proc pending*[T](held: HeldCalls[T]): int =
  ## How many held calls have not been answered at all.
  for call in held.calls:
    if not call.answered: inc result

proc `[]`*[T](held: HeldCalls[T]; at: int): proc(answer: DataResult[T]) {.closure.} =
  ## A callback that answers call `at`, as the seam's own callback would.
  let call = held.calls[at]
  result = proc(answer: DataResult[T]) = call.settle(answer)

proc `[]`*[T](held: HeldCalls[T]; at: BackwardsIndex): proc(answer: DataResult[T]) {.closure.} =
  ## `held[^1]` is the last call held, and so on.
  held[held.calls.len - int(at)]

iterator items*[T](held: HeldCalls[T]): proc(answer: DataResult[T]) {.closure.} =
  ## The callbacks of the calls held so far, in call order (see `[]`).
  for at in 0 ..< held.calls.len:
    yield held[at]

proc answer*[T](held: HeldCalls[T]; at: int; value: T) =
  ## Answers call `at` with `value`.
  held.calls[at].settle(success(value))

proc fail*[T](held: HeldCalls[T]; at: int; reason: string) =
  ## Fails call `at` with `reason`.
  held.calls[at].settle(failure[T](reason))

# ---------------------------------------------------------------------------
# The data-source stand-in
# ---------------------------------------------------------------------------

type
  StandInLoad* = enum
    ## The loads whose behaviour a stand-in's parameters choose.
    slFleet = "fleet"                ## `loadFleet`, the session listing
    slInitiatives = "initiatives"    ## `loadInitiatives`, the plans

  StandInSourceParams* = object
    ## Everything that tells one stand-in from another.
    label*: string
    snapshot*: FleetSnapshot         ## What the listing answers.
    initiatives*: seq[Initiative]    ## What the plans answer.
    sessionEvents*: seq[(string, seq[JsonNode])]
      ## Each session's events, oldest first (`loadSessionEvents`).
    holding*: set[StandInLoad]
      ## Loads whose calls are held until answered; a held load is held,
      ## failing or not.
    failing*: set[StandInLoad]       ## Loads that answer at once with `failure`.
    failure*: string
    noProgressEvents*: bool
      ## True: no progress stream (the seam's base answer, "does not
      ## provide progress events").
    keepsProgressCallbacks*: bool
      ## Also keep every progress callback raw (`rawProgressCallbacks`).
    sendAfterPlans*: seq[ProgressEvent]
      ## Sent once each, right after a plans load is answered successfully.

  StandInDataSource* = ref object of SnapshotDataSource
    ## A snapshot source whose answers its parameters shape (see the module
    ## comment).
    holding*: set[StandInLoad]
    failing*: set[StandInLoad]
    failure*: string
    noProgressEvents*: bool
    keepsProgressCallbacks*: bool
    sendAfterPlans*: seq[ProgressEvent]
      ## Still to send; emptied when sent, and may be refilled.
    heldFleet*: HeldCalls[FleetSnapshot]
    heldInitiatives*: HeldCalls[seq[Initiative]]
    rawProgressCallbacks*: seq[ProgressCallback]
      ## Every progress callback given, when `keepsProgressCallbacks`.

proc standInSourceParams*(initiatives: seq[Initiative] = @[];
                          snapshot = FleetSnapshot();
                          label = "stand-in source";
                          sessionEvents: seq[(string, seq[JsonNode])] = @[];
                          holding: set[StandInLoad] = {};
                          failing: set[StandInLoad] = {};
                          failure = "the stand-in source failed";
                          noProgressEvents = false;
                          keepsProgressCallbacks = false;
                          sendAfterPlans: seq[ProgressEvent] = @[]): StandInSourceParams =
  ## The parameters; the defaults answer every load at once and keep an
  ## open, quiet progress stream, as the snapshot source does.
  StandInSourceParams(label: label, snapshot: snapshot, initiatives: initiatives,
    sessionEvents: sessionEvents, holding: holding, failing: failing,
    failure: failure, noProgressEvents: noProgressEvents,
    keepsProgressCallbacks: keepsProgressCallbacks, sendAfterPlans: sendAfterPlans)

proc newStandInDataSource*(params: StandInSourceParams): StandInDataSource =
  ## The stand-in for `params`. Each call makes a fresh source: two stories
  ## never share data or held calls.
  StandInDataSource(label: params.label, snapshot: params.snapshot,
    initiatives: params.initiatives, sessionEvents: params.sessionEvents,
    holding: params.holding, failing: params.failing, failure: params.failure,
    noProgressEvents: params.noProgressEvents,
    keepsProgressCallbacks: params.keepsProgressCallbacks,
    sendAfterPlans: params.sendAfterPlans)

method loadFleet*(source: StandInDataSource; done: FleetCallback) =
  ## The listing: held, failed, or answered at once with `snapshot`.
  if slFleet in source.holding: source.heldFleet.hold(done)
  elif slFleet in source.failing: done(failure[FleetSnapshot](source.failure))
  else: done(success(source.snapshot))

proc sendQueued(source: StandInDataSource) =
  let queued = source.sendAfterPlans
  source.sendAfterPlans = @[]
  for event in queued:
    discard source.sendProgress(event)

method loadInitiatives*(source: StandInDataSource; done: InitiativesCallback) =
  ## The plans: held, failed, or answered at once with `initiatives`. A
  ## successful answer, held or not, is followed at once by the queued
  ## `sendAfterPlans` events.
  let answerThenSend = proc(answer: DataResult[seq[Initiative]]) =
    done(answer)
    if answer.ok: source.sendQueued()
  if slInitiatives in source.holding: source.heldInitiatives.hold(answerThenSend)
  elif slInitiatives in source.failing:
    answerThenSend(failure[seq[Initiative]](source.failure))
  else: answerThenSend(success(source.initiatives))

method subscribeProgress*(source: StandInDataSource;
                          callback: ProgressCallback): ProgressSubscription =
  ## The snapshot source's stream (it sends what `sendProgress` sends), or
  ## the seam's "does not provide" answer when `noProgressEvents`.
  if source.keepsProgressCallbacks: source.rawProgressCallbacks.add callback
  if not source.noProgressEvents:
    procCall subscribeProgress(SnapshotDataSource(source), callback)
  else:
    procCall subscribeProgress(AgentHarborDataSource(source), callback)

# ---------------------------------------------------------------------------
# The input-command stand-in
# ---------------------------------------------------------------------------

type
  StandInCommandSource* = ref object of ScriptedCommandSource
    ## The scripted command source, with its discovery answers held when
    ## `holdsDiscovery` is set.
    holdsDiscovery*: bool
    heldDiscoveries*: HeldCalls[seq[InputCommand]]
    discoverySurfaces: seq[string]

proc newStandInCommandSource*(commands: seq[InputCommand];
                              rowsFor: proc(command, text: string): seq[ResultRow] = nil;
                              label = "stand-in Agent Harbor commands";
                              holdsDiscovery = false): StandInCommandSource =
  StandInCommandSource(label: label, commands: commands, rowsFor: rowsFor,
                       holdsDiscovery: holdsDiscovery)

method discover*(s: StandInCommandSource; surface: string; done: DiscoveryCallback) =
  ## Held when `holdsDiscovery`; otherwise answered as the scripted source
  ## answers.
  if s.holdsDiscovery:
    s.heldDiscoveries.hold(done)
    s.discoverySurfaces.add surface
  else:
    procCall discover(ScriptedCommandSource(s), surface, done)

proc answerDiscovery*(s: StandInCommandSource; at: int) =
  ## Answers held discovery `at` as the scripted source would now: the
  ## commands it lists at this moment on the surface that call named (or
  ## its `unreachable` failure).
  let call = s.heldDiscoveries[at]
  procCall discover(ScriptedCommandSource(s), s.discoverySurfaces[at],
                    proc(answer: DataResult[seq[InputCommand]]) = call(answer))

proc failDiscovery*(s: StandInCommandSource; at: int; reason: string) =
  ## Fails held discovery `at` with `reason`.
  s.heldDiscoveries.fail(at, reason)
