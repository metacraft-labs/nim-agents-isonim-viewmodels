## A viewmodel's loads through the data-source seam, as IsoNim async values.
##
## A load of `AgentHarborDataSource` (`loadInitiatives`, `loadFleet`, …)
## takes a callback that the source calls exactly once, with the answer or
## the reason there is none, possibly while the load is still being called
## (the fixture and snapshot sources do), possibly much later (a live
## source), possibly never (the pending source). `createSourceLoad` turns
## one such load into an `AsyncValue` (`isonim/services/async_value`), so a
## viewmodel keeps no load counter, no stale-answer test and no hand-written
## loading state of its own:
##
## - the value asks its question when `input` first yields one (`some`),
##   and `refresh` asks it again; an answer to a replaced question, or one
##   that arrives after the viewmodel was disposed, writes nothing. Inside
##   a `batch`, the async value replaces its flight only when the batch
##   that changed `input` ends, and only if `input` then yields another
##   question: a selection moved away and back inside one batch keeps its
##   flight. So until the batch ends a source may still deliver the old
##   question's answer, and the flight takes it; nothing here can tell at
##   delivery whether that flight will be kept, so a load whose question
##   changes inside a batch must not treat such an answer as the new
##   question's (a chained load drops it, below; a viewmodel derives what
##   it shows from the value's status, which is right once the batch ends);
## - `onDone` is called with each answer of the current question, in the
##   same batch as the status turns ready, so the viewmodel folds the answer
##   into its own state there and a view never sees the new status with the
##   old data. Inside a batch that changes the question it is also called
##   with the old question's answer when the old flight takes one (above),
##   so a hook that folds belongs to a load whose question does not change,
##   or to a chained load;
## - its status reads in the viewmodels' usual vocabulary through
##   `asyncStateOf`: `asIdle` before the first load, `asLoading` while a load
##   is out (also when an earlier answer is still shown), `asReady`,
##   `asError` with the source's reason as the value's `error`.
##
## - with `marks` and `element`, each answer records the element's
##   readiness marks (`isonim/services/readiness`: `<element>:first` and
##   `<element>`, at once, since an answer comes whole); the viewmodel
##   starts each load's marks (`beginLoad`). The async value records them
##   as the answer is delivered, which is right for a question that does
##   not change (a load asked again with `refresh`, which replaces the
##   flight at once). For a question that changes, an answer to the old
##   one delivered inside the batch that changed it would record the new
##   question's marks (above: its flight is still live there), so such a
##   load records them with `markShownAnswers` instead, from what the value
##   shows once the batch has ended.
##
## - `createSourceLookup` is the same for a load whose `missing` answer
##   (`DataResult.missing`: the source does not hold what was asked for, a
##   404) is shown apart from a failure: the answer is the `DataResult`
##   itself when it is found or missing, so the kind survives (a value's
##   failure carries only its message); `lookupStateOf` reads a missing
##   answer as `asError` and `missingReasonOf` gives its reason, while
##   `error` stays the reason of a real failure only. Its readiness marks
##   are recorded for a found answer only: a missing one shows no data.
##
## - `createChainedLoad` is a load asked once per answer of another load
##   (its parent): the link spans of a session's messages after each answer
##   of its history. The parent's answer hook records each answer it shows
##   as a new `SourceAnswer` (`answerOf`), and the chained load's question
##   is that answer, which is equal to no other answer. So the chained load
##   is asked again for every answer of the parent, a reload's answer to
##   the same question included, even when the reload and its answer come
##   in one batch (a `batch` around a reload, with a source that answers
##   while it is called), where the parent's status goes from `ready` back
##   to `ready` with no change a reader could see. A question keyed on the
##   parent's status would not be asked again then. An answer of the
##   chained load for an answer the parent no longer yields is dropped
##   when it is delivered, inside a batch too: since each answer of the
##   parent is a new `SourceAnswer`, one the parent no longer yields is
##   never yielded again, so its flight is superseded for good, whether
##   or not the batch has ended. The parent's owner withdraws its answer
##   (yields nil) at once when it loads again, so an answer of the chained
##   load that comes while the reload is out, or after it failed, writes
##   nothing either. A load asked once per request rather than per answer
##   of a parent (the inbox's reads) is the same form: each request is a
##   new `SourceAnswer`, so a newer one supersedes an older one for good.
##
## - `createChainedFanOut` is a chained load of many items, one load each
##   (`sourceFanOut`, the callback form of `isonim/services/fan_out`'s
##   `fanOut`): the catalog of each platform the fleet offers, after each
##   answer of the offers. Each item's outcome comes as a `FanOutChunk` (its
##   index and an `Outcome`: answered, or failed with the reason), folded by
##   the viewmodel as it comes; the value is `done` once all have come. It
##   is chained as `createChainedLoad` is, with the same precondition and
##   the same delivery check (`whileAnswered`, which a load made by hand for
##   one answer of a parent also uses).
##
## Why a stream of one chunk (`fromCallbacks` and `createAsyncStream`)
## rather than `createAsyncFromCallback`: a source that answers while the
## load is called must be shown at once, in the propagation that asked, as
## these viewmodels always did; `createAsyncFromCallback` carries its answer
## through a platform future, which shows it one future step later. A
## stream's chunk is folded when it is emitted.

import std/options

import isonim/core/[batch, computation]
import isonim/viewmodel
import isonim/services/[async_value, callbacks, fan_out, readiness, streams]
import ./data_source

export async_value, fan_out, options, readiness

proc asyncStateOf*(status: AsyncStatus): AsyncState =
  ## An async value's status in the viewmodels' `AsyncState` vocabulary. A
  ## reload that still shows the previous answer (`pending`) reads
  ## `asLoading`, as a reload always has here.
  case status
  of AsyncStatus.idle: asIdle
  of AsyncStatus.loading, AsyncStatus.pending: asLoading
  of AsyncStatus.ready: asReady
  of AsyncStatus.failed: asError

proc sourceLoad*[T](start: proc(done: proc(answer: DataResult[T]) {.closure.})):
    ServiceStream[T] =
  ## One load of the seam as a stream: `start` calls the source with the
  ## callback it answers through. A successful answer is the stream's one
  ## chunk, then its end, in one batch; a failed one fails the stream with
  ## the source's reason. Only the current flight's answer reaches the value
  ## (`Sink.wrap`).
  fromCallbacks(proc(sink: Sink[T]): Uninstall =
    start(sink.wrap(proc(answer: DataResult[T]) =
      if answer.ok:
        let value = answer.value
        batch proc() =
          sink.emit(value)
          sink.finish()
      else:
        sink.fail(answer.error)))
    nil)  # a load leaves nothing to undo: the source answers once and forgets

proc createSourceLoad*[S, T](
    input: proc(): Option[S];
    load: proc(question: S; done: proc(answer: DataResult[T]) {.closure.});
    onDone: proc(question: S; value: T);
    marks: ReadinessMarks = nil; element = "";
    onFailed: proc(question: S; error: string) = nil): AsyncValue[T] =
  ## An async value over one load of the seam: `load(question, done)` is
  ## called for each question `input` yields (`none` asks nothing) and for
  ## each `refresh`; each answer replaces the value whole, and `onDone` is
  ## called with it; with `marks`, each answer marks `element` ready (see
  ## the module documentation). `onFailed`, when given, is called with the
  ## source's reason when the current question fails, in the batch that
  ## shows the failure, as `onDone` is for an answer.
  let settled =
    if onFailed == nil: nil
    else:
      proc(question: Option[S]; outcome: Outcome[T]) =
        if outcome.kind == OutcomeKind.failed:
          onFailed(question.get, outcome.error)
  createAsyncStream[Option[S], T, T](
    input,
    proc(question: Option[S]): ServiceStream[T] =
      let asked = question.get
      sourceLoad[T](proc(done: proc(answer: DataResult[T]) {.closure.}) =
        load(asked, done)),
    proc(question: Option[S]): T = default(T),
    proc(acc: var T; chunk: T) = acc = chunk,
    marks = marks, element = element,
    onDone = proc(question: Option[S]; value: T) = onDone(question.get, value),
    onSettled = settled)

type
  SourceAnswer*[S] = ref object
    ## One answer of a load to `question`, told apart from every other
    ## answer by identity (`==` of a `ref`), so a load keyed on it
    ## (`createChainedLoad`) is asked once per answer, two answers to the
    ## same question included.
    question*: S

proc answerOf*[S](question: S): SourceAnswer[S] =
  ## A new answer to `question`, for the parent's answer hook to record.
  SourceAnswer[S](question: question)

proc chainedQuestion[S](answered: proc(): SourceAnswer[S]):
    proc(): Option[SourceAnswer[S]] =
  ## The question of a load chained on `answered`: its answer, `none` for
  ## nil.
  result = proc(): Option[SourceAnswer[S]] =
    let answer = answered()
    if answer.isNil: none(SourceAnswer[S]) else: some(answer)

proc whileAnswered*[S, T](answered: proc(): SourceAnswer[S];
                          answer: SourceAnswer[S];
                          done: proc(reply: DataResult[T]) {.closure.}):
    proc(reply: DataResult[T]) {.closure.} =
  ## `done`, dropped when it is delivered unless `answered` (read untracked)
  ## still yields `answer`: the delivery check of a chained load, for a load
  ## made by hand for one answer of a parent. Sound under the precondition
  ## of `createChainedLoad`: an answer no longer yielded is never yielded
  ## again, so what was asked for it is superseded for good, inside a batch
  ## that has not ended yet too.
  result = proc(reply: DataResult[T]) =
    if untrack(answered) != answer: return
    done(reply)

proc createChainedLoad*[S, T](
    answered: proc(): SourceAnswer[S];
    load: proc(question: S; done: proc(answer: DataResult[T]) {.closure.});
    onDone: proc(question: S; value: T);
    marks: ReadinessMarks = nil; element = "";
    onFailed: proc(question: S; error: string) = nil): AsyncValue[T] =
  ## `createSourceLoad` asked once per answer of a parent load (see the
  ## module documentation): `answered` (tracked) yields the parent's answer
  ## shown, or nil to ask nothing (the parent has not answered, or a new
  ## load of it is out); `load` and `onDone` are called with that answer's
  ## question. Each new answer replaces the chained load in flight, and an
  ## answer of the chained load for an older answer of the parent writes
  ## nothing, inside a batch too: it is dropped when it is delivered unless
  ## `answered` (read again, untracked) still yields the answer it was
  ## asked for (`whileAnswered`). Yield nil at once when the parent loads
  ## again, so an answer still out for its previous answer is dropped as
  ## well. `onFailed`, when given, is called with the reason of a failure
  ## of the current answer's load (as in `createSourceLoad`); a dropped
  ## failure calls nothing.
  ##
  ## Precondition: every answer `answered` yields is a new `SourceAnswer`
  ## (`answerOf`), never one it yielded before. The delivery check rests on
  ## it: an answer no longer yielded is then never yielded again, so its
  ## flight cannot be kept when the batch ends. A question that could come
  ## back (an id) would break it: inside one batch it could move away and
  ## back, the async value would keep the flight and start none, and the
  ## dropped answer would leave the load waiting for good.
  createSourceLoad[SourceAnswer[S], T](
    chainedQuestion(answered),
    proc(answer: SourceAnswer[S]; done: proc(answer: DataResult[T]) {.closure.}) =
      # Asked for an answer of the parent it no longer yields: superseded
      # (see the precondition above), inside a batch that has not ended
      # yet too, where the flight is still live.
      load(answer.question, whileAnswered(answered, answer, done)),
    proc(answer: SourceAnswer[S]; value: T) = onDone(answer.question, value),
    marks, element,
    if onFailed == nil: nil
    else:
      proc(answer: SourceAnswer[S]; error: string) =
        onFailed(answer.question, error))

proc sourceFanOut*[I, T](items: openArray[I];
    load: proc(item: I; done: proc(answer: DataResult[T]) {.closure.});
    onChunk: proc(chunk: FanOutChunk[T]) = nil): ServiceStream[FanOutChunk[T]] =
  ## `fanOut` (`isonim/services/fan_out`) for the seam's callback loads: one
  ## load per item, all asked at once, each answer one chunk carrying the
  ## item's index and its `Outcome` (`answered`, or `failed` with the
  ## source's reason), emitted in the order the answers come; the stream
  ## finishes in the batch of the last one, and an empty list finishes at
  ## once. `onChunk` is called with each chunk in the batch that folds it,
  ## after the value holds it. Only the current flight's answers reach the
  ## value (`Sink.wrap`), and a second answer for one item is dropped.
  ##
  ## Why not `fanOut` itself: it takes futures, and a future's answer is
  ## shown one future step after the callback delivers it, while a source
  ## that answers while it is called must be shown at once (the module
  ## documentation's reason for a stream of one chunk).
  let data = @items
  fromCallbacks(proc(sink: Sink[FanOutChunk[T]]): Uninstall =
    if data.len == 0:
      sink.finish()
      return nil
    var answered = newSeq[bool](data.len)
    var left = data.len
    proc answerFor(index: int): proc(answer: DataResult[T]) {.closure.} =
      # A proc of its own, so each item's callback keeps its own index (a
      # closure made in a loop body shares the loop's variables).
      sink.wrap(proc(answer: DataResult[T]) =
        if answered[index]: return
        answered[index] = true
        dec left
        let chunk =
          if answer.ok:
            FanOutChunk[T](index: index, outcome: Outcome[T](
              kind: OutcomeKind.answered, value: answer.value))
          else:
            FanOutChunk[T](index: index, outcome: Outcome[T](
              kind: OutcomeKind.failed, error: answer.error))
        let last = left == 0
        batch proc() =
          sink.emit(chunk)
          if onChunk != nil: onChunk(chunk)
          if last: sink.finish())
    for i, item in data:
      if not sink.isCurrent: break   # replaced while an earlier answer folded
      load(item, answerFor(i))
    nil)  # nothing to undo: each load answers once and forgets

proc createChainedFanOut*[S, I, T](
    answered: proc(): SourceAnswer[S];
    items: proc(question: S): seq[I];
    load: proc(question: S; item: I; done: proc(answer: DataResult[T]) {.closure.});
    onChunk: proc(question: S; chunk: FanOutChunk[T]);
    onDone: proc(question: S) = nil;
    marks: ReadinessMarks = nil; element = ""): AsyncValue[seq[FanOutChunk[T]]] =
  ## A fan-out (`sourceFanOut`) asked once per answer of a parent load, as
  ## `createChainedLoad` is, under the same precondition and with the same
  ## delivery check: for the answer `answered` yields, `items` lists what
  ## to load and `load` loads one item; `onChunk` is called with each
  ## item's outcome as it comes, so the viewmodel folds it into its own
  ## state there, and `onDone` once every item has answered. The value is
  ## the chunks so far, `done` once all have come. A new answer of the
  ## parent, or nil, replaces the fan in flight; an outcome still out for
  ## an older answer writes nothing. With `marks`, the first outcome marks
  ## `element:first` and the last `element`.
  let current = chainedQuestion(answered)
  createAsyncStream[Option[SourceAnswer[S]], FanOutChunk[T], seq[FanOutChunk[T]]](
    current,
    proc(question: Option[SourceAnswer[S]]): ServiceStream[FanOutChunk[T]] =
      let answer = question.get
      sourceFanOut[I, T](items(answer.question),
        proc(item: I; done: proc(reply: DataResult[T]) {.closure.}) =
          load(answer.question, item, whileAnswered(answered, answer, done)),
        proc(chunk: FanOutChunk[T]) = onChunk(answer.question, chunk)),
    proc(question: Option[SourceAnswer[S]]): seq[FanOutChunk[T]] = @[],
    proc(acc: var seq[FanOutChunk[T]]; chunk: FanOutChunk[T]) = acc.add(chunk),
    marks = marks, element = element,
    onDone = proc(question: Option[SourceAnswer[S]]; chunks: seq[FanOutChunk[T]]) =
      if onDone != nil: onDone(question.get.question))

proc markShownAnswers*[S, T](value: AsyncValue[T]; input: proc(): S;
                             marks: ReadinessMarks; element: string) =
  ## Records `element`'s readiness marks (first and complete at once) when
  ## `value` shows the whole answer to its current question (`done`), for
  ## a load whose question (`input`, the value's own) changes; pass no
  ## marks to the load itself then. An effect, created under the current
  ## owner (the viewmodel's), so it ends with it.
  ##
  ## Why from what is shown rather than when the answer is delivered:
  ## inside a batch that changes the question, the old question's flight
  ## is still live and takes its answer (see the module documentation);
  ## whether that flight is kept is known only when the batch ends (the
  ## question may have come back to it). `done` is read after the batch,
  ## so an answer to a question replaced in it records nothing, and one
  ## to a question that came back records its marks. The effect also
  ## reads `input`, so a new question answered within the batch that asks
  ## it (a source that answers while it is called), where `done` reads true
  ## before and after, still records the marks of its load.
  createEffect proc() =
    discard input()
    if value.done: marks.markComplete(element)

proc createSourceLookup*[S, T](
    input: proc(): Option[S];
    load: proc(question: S; done: proc(answer: DataResult[T]) {.closure.});
    onFound: proc(question: S; value: T);
    marks: ReadinessMarks = nil; element = ""): AsyncValue[DataResult[T]] =
  ## `createSourceLoad` for a load whose `missing` answer is not a failure
  ## but an answer: the value is the source's `DataResult` when it found
  ## what was asked for or answered that it does not hold it, and fails
  ## with the source's reason otherwise. `onFound` is called with each found
  ## answer of the current question; a missing one leaves what the
  ## viewmodel holds as it is. With `marks`, each found answer marks
  ## `element` ready (first and complete at once).
  createSourceLoad[S, DataResult[T]](
    input,
    proc(question: S; done: proc(answer: DataResult[DataResult[T]]) {.closure.}) =
      load(question, proc(answer: DataResult[T]) =
        if answer.ok or answer.missing: done(success(answer))
        else: done(failure[DataResult[T]](answer.error))),
    proc(question: S; answer: DataResult[T]) =
      if answer.ok:
        onFound(question, answer.value)
        if marks != nil: marks.markComplete(element))

proc isMissing[T](lookup: AsyncValue[DataResult[T]]): bool =
  ## The current question was answered `missing` (tracked).
  lookup.ready and lookup.withVal(proc(answer: DataResult[T]): bool =
    not answer.ok)

proc lookupStateOf*[T](lookup: AsyncValue[DataResult[T]]): AsyncState =
  ## A lookup's status in the viewmodels' vocabulary (tracked): as
  ## `asyncStateOf`, and `asError` for an answer that the source does not
  ## hold what was asked for.
  if lookup.isMissing: asError else: asyncStateOf(lookup.status)

proc missingReasonOf*[T](lookup: AsyncValue[DataResult[T]]): string =
  ## Why the source does not hold what the current question asked for, ""
  ## unless it answered `missing` (tracked).
  if not lookup.isMissing: return ""
  lookup.withVal(proc(answer: DataResult[T]): string = answer.error)
