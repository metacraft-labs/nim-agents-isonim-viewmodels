## An approval request's verdict through `LiveDataSource.submitAction` and the
## decider its host supplies (CTF-M13 (d); agent-harbor
## `specs/Interactive-Login-Requests.md` APR-AREQ12).
##
## A front-end never signs a decision: its host runs `ah approvals decide`
## as an enrolled front-end, behind nim-agents' `ApprovalRequestDecider`.
## What the live source must do with an approval request's verdict:
##
## - with a decider: hand it the verdict, never send the action to the
##   server itself, and answer from `pump()` with what the decider said: a
##   decision as success, a refusal as a failure carrying its reason;
## - answer a verdict the decider cannot take (a rejection with no reason)
##   as a failure, without asking the decider;
## - answer on a later `pump()` when the decider answers later (the
##   operating system's confirmation takes as long as the person does);
## - without a decider: refuse as before, naming the person credential.
##
## The decider here records and answers as told: it stands for the host's
## process runner, which CodeTracer tests against the real `ah`. The source
## is a real `LiveDataSource`; no server is reached, because none of these
## actions goes to one (the base URL is a closed loopback port).
##
## Falsifying mutation: let `submitAction` answer the decider's outcome
## inside `submitAction` instead of on `pump()`; the "answers from pump"
## checks fail. Native only, as the live source is.

import std/[strutils, unittest]
import nim_everywhere
import nim_agents/agent_harbor/[operator_actions, approval_requests]
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source

type RecordingDecider = ref object of ApprovalRequestDecider
  verdicts: seq[ApprovalRequestVerdict]
  answer: ApprovalRequestOutcome
  later: bool                       ## keep `done` and answer when told
  held: seq[ApprovalOutcomeCallback]
  enrolled: bool

method available(d: RecordingDecider): bool = d.enrolled

method decide(d: RecordingDecider; verdict: ApprovalRequestVerdict;
              done: ApprovalOutcomeCallback) =
  d.verdicts.add verdict
  if d.later: d.held.add done else: done(d.answer)

proc source(): LiveDataSource =
  newLiveDataSource("http://127.0.0.1:9")

type Answers = ref seq[DataResult[ActionReceipt]]

proc submitted(s: LiveDataSource; action: OperatorAction; answers: Answers) =
  let before = answers[].len
  s.submitAction(action, proc(answer: DataResult[ActionReceipt]) =
    answers[].add answer)
  check answers[].len == before   # never inside submitAction

suite "an approval request's verdict through the live source's decider":
  test "a decision answers success from pump, and nothing goes to the server":
    let s = source()
    let d = RecordingDecider(answer: decided(true), enrolled: true)
    s.useApprovalDecider(d)
    check s.decidesApprovalRequests
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = true,
                                      itemId = "i1", server = "fleet"), answers)
    discard s.pump()
    check answers[].len == 1
    check answers[][0].ok
    check answers[][0].value.action.requestId == "apr-7"
    check "approved" in answers[][0].value.message
    check d.verdicts.len == 1
    check d.verdicts[0].requestId == "apr-7"
    check d.verdicts[0].approve
    check d.verdicts[0].itemId == "i1"
    check d.verdicts[0].server == "fleet"
    s.close()

  test "a rejection is decided with its reason":
    let s = source()
    let d = RecordingDecider(answer: decided(false), enrolled: true)
    s.useApprovalDecider(d)
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = false,
                                      reason = "not this vendor"), answers)
    discard s.pump()
    check answers[].len == 1
    check answers[][0].ok
    check "rejected" in answers[][0].value.message
    check d.verdicts[0].reason == "not this vendor"
    s.close()

  test "a refusal is a failure in the decider's words":
    let s = source()
    let d = RecordingDecider(enrolled: true,
      answer: refused("not confirmed: polkit did not authenticate you"))
    s.useApprovalDecider(d)
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = true), answers)
    discard s.pump()
    check answers[].len == 1
    check not answers[][0].ok
    check answers[][0].error == "not confirmed: polkit did not authenticate you"
    check answers[][0].value.action.requestId == "apr-7"
    s.close()

  test "a rejection with no reason is refused without asking the decider":
    let s = source()
    let d = RecordingDecider(answer: decided(false), enrolled: true)
    s.useApprovalDecider(d)
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = false), answers)
    discard s.pump()
    check answers[].len == 1
    check not answers[][0].ok
    check "reason" in answers[][0].error
    check d.verdicts.len == 0
    s.close()

  test "a decider that answers later is answered on a later pump":
    let s = source()
    let d = RecordingDecider(later: true, enrolled: true)
    s.useApprovalDecider(d)
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = true), answers)
    discard s.pump()
    check answers[].len == 0          # the person has not confirmed yet
    check d.held.len == 1
    d.held[0](decided(true))
    check answers[].len == 0          # still not inside the decider's call
    discard s.pump()
    check answers[].len == 1
    check answers[][0].ok
    s.close()

  test "a decider that is not available does not decide here":
    let s = source()
    s.useApprovalDecider(RecordingDecider(answer: decided(true), enrolled: false))
    check not s.decidesApprovalRequests
    s.close()

  test "without a decider the request is refused, naming the person credential":
    let s = source()
    check not s.decidesApprovalRequests
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = true), answers)
    discard s.pump()
    check answers[].len == 1
    check not answers[][0].ok
    check "person credential" in answers[][0].error
    s.close()

  test "a closed source drops what the decider answers afterwards":
    let s = source()
    let d = RecordingDecider(later: true, enrolled: true)
    s.useApprovalDecider(d)
    let answers = new(seq[DataResult[ActionReceipt]])
    s.submitted(decideApprovalRequest("s1", "apr-7", approve = true), answers)
    s.close()
    d.held[0](decided(true))
    discard s.pump()
    check answers[].len == 0
