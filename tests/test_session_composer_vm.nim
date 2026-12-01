## The composer at the foot of an Agent Harbor session's tab
## (`SessionComposerVM`) and the item the tab holds (`heldItemOf`): what a
## Send and a Stop hand the source, the lines each shows for each answer,
## and that nothing is sent twice or empty.
##
## Test doubles, and why each is justified:
##
## - `ScriptedActionSource` is the prototypes' production source for writes:
##   it answers each action from its script and records what it received,
##   so these tests read exactly what the composer handed a source. The
##   live source's dispatch of the same actions to a real server is tested
##   in `test_live_actions.nim`.
##
## Expected texts and records are written out by hand from the invented
## inbox (`synthetic_inbox.nim`).

import std/unittest
import isonim/core/[owner, signals]
import nim_agents_isonim_viewmodels

const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"

suite "the composer":
  test "a Send hands the session its instruction, and Sent empties the field":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      check vm.sendLine == ""
      check not vm.canSend
      vm.setText("Now add a test for the logger.")
      check vm.canSend
      check vm.send()
      check source.record == @["send-instruction session=" & Session &
        " text=\"Now add a test for the logger.\""]
      check vm.sendLine == InstructionSentText
      check vm.text.val == ""
      check not vm.sendFailed

  test "an empty instruction sends nothing and says why":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      vm.setText("   ")
      check not vm.send()
      check vm.validation.val == EmptyInstructionText
      check source.record.len == 0
      vm.setText("go on")
      check vm.validation.val == ""

  test "a refused instruction keeps its text and shows the reason":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaSendInstruction,
        failedWith("delivery_uncertain: the session is already running"))
      let vm = newSessionComposerVM(source, Session)
      vm.setText("try again")
      check vm.send()
      check vm.sendFailed
      check vm.sendLine == InstructionNotSentPrefix & "delivery_uncertain: the session is already running"
      check vm.text.val == "try again"

  test "one instruction in flight; text typed meanwhile is kept":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaSendInstruction, neverAnswered())
      let vm = newSessionComposerVM(source, Session)
      vm.setText("first")
      check vm.send()
      check vm.sending
      check vm.sendLine == InstructionSendingText
      vm.setText("second")
      check not vm.canSend
      check not vm.send()
      check source.record.len == 1
      source.script.settle(0, true)
      check vm.sendLine == InstructionSentText
      check vm.text.val == "second"
      check vm.send()
      check source.record.len == 2

  test "Stop asks the server to stop the turn, and shows its answer":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaStopSession, neverAnswered())
      let vm = newSessionComposerVM(source, Session, server = "build-09")
      check vm.stopLine == ""
      check vm.stop()
      check vm.stopping
      check vm.stopLine == StoppingText
      check not vm.stop()
      check source.record == @["stop-session server=build-09 session=" & Session]
      source.script.settle(0, false, "session_not_running")
      check vm.stopFailed
      check vm.stopLine == CouldNotStopPrefix & "session_not_running"
      source.script.setRule(oaStopSession, confirmed())
      check vm.stop()
      check vm.stopLine == StopRequestedText

  test "a Stop is not queued behind an instruction that is out":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaSendInstruction, neverAnswered())
      let vm = newSessionComposerVM(source, Session)
      vm.setText("long task")
      check vm.send()
      check vm.stop()
      check source.record.len == 2

  test "a source that cannot send shows the instruction as not sent":
    createRoot proc(disposeRoot: proc()) =
      let vm = newSessionComposerVM(newPendingDataSource("never"), Session)
      vm.setText("hello")
      discard vm.send()
      check vm.sendLine != InstructionSentText

suite "the item a session's tab holds":
  test "a question or a permission gate of that session, in the server's order":
    createRoot proc(disposeRoot: proc()) =
      let inbox = newInboxVM(inboxFixture("populated"))
      inbox.load()
      let question = inbox.heldItemOf("", sessionIdOf(1))
      check question.found
      check question.item.kind == ikBlockedQuestion
      let permission = inbox.heldItemOf("", sessionIdOf(3))
      check permission.found
      check permission.item.kind == ikPermissionGate
      # An ended turn, a sign-in and a feedback request do not hold the tab.
      for n in [2, 4, 5]:
        check not inbox.heldItemOf("", sessionIdOf(n)).found
      # Another server's session of the same id is another session.
      check not inbox.heldItemOf("build-01", sessionIdOf(1)).found
