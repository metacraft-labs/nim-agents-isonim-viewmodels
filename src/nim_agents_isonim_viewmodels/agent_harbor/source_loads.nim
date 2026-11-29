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
##   that arrives after the viewmodel was disposed, writes nothing;
## - `onDone` is called with each answer of the current question, in the
##   same batch as the status turns ready, so the viewmodel folds the answer
##   into its own state there and a view never sees the new status with the
##   old data;
## - its status reads in the viewmodels' usual vocabulary through
##   `asyncStateOf`: `asIdle` before the first load, `asLoading` while a load
##   is out (also when an earlier answer is still shown), `asReady`,
##   `asError` with the source's reason as the value's `error`.
##
## - with `marks` and `element`, each answer records the element's
##   readiness marks (`isonim/services/readiness`: `<element>:first` and
##   `<element>`, at once, since an answer comes whole); the viewmodel
##   starts each load's marks (`beginLoad`).
##
## Why a stream of one chunk (`fromCallbacks` and `createAsyncStream`)
## rather than `createAsyncFromCallback`: a source that answers while the
## load is called must be shown at once, in the propagation that asked, as
## these viewmodels always did; `createAsyncFromCallback` carries its answer
## through a platform future, which shows it one future step later. A
## stream's chunk is folded when it is emitted.

import std/options

import isonim/core/batch
import isonim/viewmodel
import isonim/services/[async_value, callbacks, readiness, streams]
import ./data_source

export async_value, options, readiness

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
    marks: ReadinessMarks = nil; element = ""): AsyncValue[T] =
  ## An async value over one load of the seam: `load(question, done)` is
  ## called for each question `input` yields (`none` asks nothing) and for
  ## each `refresh`; each answer replaces the value whole, and `onDone` is
  ## called with it; with `marks`, each answer marks `element` ready (see
  ## the module documentation).
  createAsyncStream[Option[S], T, T](
    input,
    proc(question: Option[S]): ServiceStream[T] =
      let asked = question.get
      sourceLoad[T](proc(done: proc(answer: DataResult[T]) {.closure.}) =
        load(asked, done)),
    proc(question: Option[S]): T = default(T),
    proc(acc: var T; chunk: T) = acc = chunk,
    marks = marks, element = element,
    onDone = proc(question: Option[S]; value: T) = onDone(question.get, value))
