## An inbox item's page (`InboxItemVM`) and the shared action tracker
## (`ActionTracker`): what each kind of page shows, the answer form's
## validation, the answer states, the viewing heartbeat, the sudo password,
## and that every press reaches the scripted action seam and nothing else.
##
## Test doubles, and why each is justified:
##
## - `ScriptedActionSource` is the prototypes' production source for writes:
##   the prototypes may not write to an Agent Harbor server, so every press
##   goes to this scripted seam, which answers from its script and records
##   what it received. Its record is what these tests read.
## - The package's stand-in source (`stand_in_sources.nim`) in front of the
##   scripted source, serving its item's page with no way to send an action
##   (`noActions`): the case the base's "does not provide" answer exists for
##   (a source with no way to send an action must never show one as sent).
## - `RecordingSource` (kept, not the stand-in) serves one page and keeps
##   every action it is sent, typed, answering each at once: the approval
##   cases read the sent action's fields (its scope), and the feedback cases
##   build a page the fixtures do not hold. The stand-in sends actions
##   through the source it stands in front of, and the scripted source keeps
##   each action as text only (`record`), so neither holds the typed action
##   these checks read.
## - nim-everywhere's `FakeAsyncContext` is the page's one clock: it drives
##   the heartbeat, the readiness marks and `submit`'s expiry. One case reads
##   the host's wall clock on purpose: it pins `submit`'s default when no
##   fake clock is installed, the production path, with deadlines a century
##   apart so no run can fall between them.
##
## `PendingDataSource` (a production state source: a server that has not
## answered yet) holds each load of an item's page, so a test can answer a
## load the page replaced, or one still out when the page was disposed.
##
## Expected texts and records are written out by hand from the invented
## pages (`synthetic_inbox.nim`).

import std/[os, staticos, strutils, unittest]
import isonim/core/[owner, signals]
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents_isonim_viewmodels

proc pageOf(name: string;
            tracker: ActionTracker = nil): (ScriptedActionSource, InboxItemVM) =
  let f = itemFixture(name)
  let vm = newInboxItemVM(f.source, f.item, f.sessionId, tracker)
  vm.load()
  (f.source, vm)

suite "what each page shows":
  test "questions, an ended turn, a permission gate, approvals, a login, feedback":
    createRoot proc(disposeRoot: proc()) =
      let (_, question) = pageOf("question")
      check question.state.val == asReady
      check question.banner == "Agent has stopped and is waiting for your answer"
      check question.detail.prompt.startsWith("The old cache and the new one disagree")
      let (_, single) = pageOf("question-single")
      check single.banner == "Agent is waiting for an answer"
      check single.detail.options.len == 2
      check single.optionsNotice == ""
      let (_, none) = pageOf("question-no-options")
      check none.optionsNotice == NoOptionsText
      let (_, ended) = pageOf("ended-turn")
      check ended.banner == ""
      check ended.detail.lastReply.startsWith("Done.")
      let (_, permission) = pageOf("permission")
      var labels: seq[string]
      for o in permission.detail.permissionOptions: labels.add o.label
      check labels == @["Allow once", "Allow always", "Reject once", "Reject always"]
      let (_, sudo) = pageOf("sudo")
      check sudo.approvalLines == @[
        "systemctl restart relay in order to: load the new queue limit",
        "chown relay /var/lib/relay in order to: let the relay write its shed log"]
      let (_, network) = pageOf("network")
      check network.approvalLines ==
        @["packages.example.org in order to: download the pinned benchmark tool"]
      # The same approvals split for the page: the subject (a command, a
      # domain) on a line of its own, the purpose as the agent gave it.
      check sudo.detail.approvals[0].approvalSubject == "systemctl restart relay"
      check sudo.detail.approvals[0].approvalPurpose == "load the new queue limit"
      check sudo.detail.approvals[1].approvalSubject == "chown relay /var/lib/relay"
      check network.detail.approvals[0].approvalSubject == "packages.example.org"
      check network.detail.approvals[0].approvalPurpose == "download the pinned benchmark tool"
      let (_, login) = pageOf("login")
      check login.loginText == LocalSignInText
      let (_, feedback) = pageOf("feedback")
      check feedback.detail.feedback.attachments[0].name == "draft-notes.md"
      check not feedback.detail.draft.present
      let (_, draft) = pageOf("draft")
      check draft.detail.draft.drafter == "release-manager"
      let (_, unfamiliar) = pageOf("unfamiliar")
      check unfamiliar.leadsWithSummary
      check not question.leadsWithSummary
      for vm in [question, single, none, ended, permission, sudo, network, login,
                 feedback, draft, unfamiliar]:
        vm.dispose()
      disposeRoot()

  test "an item the source does not hold cannot be loaded; a failing source shows its error":
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("question")
      let missing = newInboxItemVM(f.source, InboxItemRef(id: "no-such-item"), "")
      missing.load()
      check missing.state.val == asError
      check missing.notice == "no item no-such-item in invented inbox item: question"
      let failing = newInboxItemVM(newFailingDataSource("the hub is restarting"),
                                   f.item, f.sessionId)
      failing.load()
      check failing.error.val == "the hub is restarting"
      check failing.notice == ""
      let pending = newInboxItemVM(newPendingDataSource(), f.item, f.sessionId)
      pending.load()
      check pending.notice == ItemLoadingNotice
      check not pending.submit()
      missing.dispose()
      failing.dispose()
      pending.dispose()
      disposeRoot()

  test "test_inbox_item_vm_login_states: pending, a carry error, cancelling, completed, failed, no request":
    createRoot proc(disposeRoot: proc()) =
      let (_, pending) = pageOf("login")
      check pending.hasLoginRequest
      check pending.loginState == lsPending
      check pending.loginText == LocalSignInText
      check pending.loginError == ""
      check pending.canCancelLogin
      check not pending.canContinueLogin
      # A carry error: the sign-in finished but the agent could not take it
      # up; the request stays pending, Cancel stays offered.
      let (_, carry) = pageOf("login-carry-error-pending")
      check carry.loginState == lsPending
      check carry.loginText == LocalSignInText
      check carry.loginError == LoginCarryErrorText
      check carry.canCancelLogin
      check not carry.canContinueLogin
      # The server's own states.
      let (cancellingSource, cancelling) = pageOf("login-cancelling")
      check cancelling.loginState == lsCancelling
      check cancelling.loginText == CancellingSignInText
      check not cancelling.canCancelLogin
      check not cancelling.canContinueLogin
      check not cancelling.cancelLogin()
      check cancellingSource.record.len == 0
      let (_, completed) = pageOf("login-completed")
      check completed.loginState == lsCompleted
      check completed.loginText ==
        "Signed in to Example Cloud \xE2\x80\x94 login complete"
      check completed.loginError == ""
      check not completed.canCancelLogin
      check completed.canContinueLogin           # moving on is the only press
      let (_, failed) = pageOf("login-failed")
      check failed.loginState == lsFailed
      check failed.loginText == SignInFailedText
      check failed.loginError == LoginFailedText
      check not failed.canCancelLogin
      check not failed.canContinueLogin
      # A login item that holds no request.
      let (emptySource, empty) = pageOf("login-none")
      check not empty.hasLoginRequest
      check empty.loginText == NoLoginRequestText
      check empty.loginError == ""
      check not empty.canCancelLogin
      check not empty.canContinueLogin
      check not empty.cancelLogin()
      check emptySource.record.len == 0
      # Another kind of page has no login line.
      let (_, question) = pageOf("question")
      check question.loginText == ""
      for vm in [pending, carry, cancelling, completed, failed, empty, question]:
        vm.dispose()
      disposeRoot()

  test "Cancel on a login request: cancelling while in flight, then no request, or refused and offered again":
    createRoot proc(disposeRoot: proc()) =
      let (source, login) = pageOf("login")
      source.script.setRule(oaCancelLogin, neverAnswered())
      check login.cancelLogin()
      check login.loginState == lsCancelling
      check login.loginText == CancellingSignInText
      check login.phaseText == ""                # the login line says it
      check not login.canCancelLogin
      check not login.cancelLogin()              # one in flight: nothing more sent
      check source.record.len == 1
      login.dispose()
      # Confirmed: the request is withdrawn and the page says there is none.
      let (confirmedSource, withdrawn) = pageOf("login")
      check withdrawn.cancelLogin()
      check not withdrawn.hasLoginRequest
      check withdrawn.loginText == NoLoginRequestText
      check withdrawn.phaseText == ""
      check not withdrawn.cancelLogin()
      check confirmedSource.record.len == 1
      withdrawn.dispose()
      # Refused: the request stays pending, the reason is shown, and Cancel
      # is offered again.
      let (refusedSource, refused) = pageOf("login")
      refusedSource.script.setRule(oaCancelLogin, failedWith("the sign-in window is busy"))
      check refused.cancelLogin()
      check refused.loginState == lsPending
      check refused.phaseText == CancelFailedText & ": the sign-in window is busy"
      check refused.canCancelLogin
      check refused.cancelLogin()
      check refusedSource.record.len == 2
      refused.dispose()
      disposeRoot()

suite "loading the page":
  test "an answer for a replaced load or a disposed page moves nothing":
    let f = itemFixture("question")
    var detail: InboxItemDetail
    f.source.loadInboxItemDetail(f.item, proc(answer: DataResult[InboxItemDetail]) =
      detail = answer.value)
    type Seen = tuple[state: AsyncState, error, unresolvable, notice: string,
                      revision: int, sessionId, prompt: string]
    var seen: seq[Seen]
    var asked: int
    createRoot proc(disposeRoot: proc()) =
      let pending = newPendingDataSource()
      let vm = newInboxItemVM(pending, f.item, "")
      proc saw() =
        seen.add (vm.state.val, vm.error.val, vm.unresolvable.val, vm.notice,
                  vm.revision.val, vm.sessionId, vm.detail.prompt)
      vm.load()
      vm.load()
      pending.pendingItemDetails[0](success(detail))           # replaced
      saw()                                                    # 0
      pending.pendingItemDetails[1](missingResult[InboxItemDetail]("gone"))
      saw()                                                    # 1
      vm.load()
      saw()                                                    # 2
      pending.pendingItemDetails[2](success(detail))
      saw()                                                    # 3
      vm.load()
      pending.pendingItemDetails[3](failure[InboxItemDetail]("the hub is restarting"))
      saw()                                                    # 4
      vm.load()
      vm.dispose()
      pending.pendingItemDetails[4](missingResult[InboxItemDetail]("gone"))
      saw()                                                    # 5
      asked = pending.pendingItemDetails.len
      disposeRoot()
    check asked == 5
    check seen[0].state == asLoading and seen[0].revision == 0
    check seen[0].prompt == "" and seen[0].sessionId == ""
    check seen[1].state == asError and seen[1].error == ""
    check seen[1].unresolvable == "gone" and seen[1].notice == "gone"
    check seen[2].state == asLoading and seen[2].unresolvable == ""
    check seen[2].notice == ItemLoadingNotice
    check seen[3].state == asReady and seen[3].revision == 1
    check seen[3].sessionId == detail.sessionId and seen[3].prompt == detail.prompt
    check seen[4].state == asError and seen[4].error == "the hub is restarting"
    check seen[4].unresolvable == "" and seen[4].prompt == detail.prompt
    # Disposed: the late answer moved nothing.
    check seen[5].state == asLoading and seen[5].unresolvable == ""
    check seen[5].revision == 1

  test "the page's readiness marks, per load, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let f = itemFixture("question")
    var detail: InboxItemDetail
    f.source.loadInboxItemDetail(f.item, proc(answer: DataResult[InboxItemDetail]) =
      detail = answer.value)
    var marks: seq[int64]
    createRoot proc(disposeRoot: proc()) =
      let pending = newPendingDataSource()
      let vm = newInboxItemVM(pending, f.item, f.sessionId)
      vm.load()
      clock.advance(15)
      marks.add vm.readiness.completeAt("inbox-item")        # -1: not yet
      pending.pendingItemDetails[0](success(detail))
      marks.add vm.readiness.firstAt("inbox-item")
      marks.add vm.readiness.completeAt("inbox-item")
      # A reload starts them again; a missing item and a failure mark nothing.
      vm.load()
      marks.add vm.readiness.completeAt("inbox-item")        # -1: a new load
      pending.pendingItemDetails[1](missingResult[InboxItemDetail]("gone"))
      marks.add vm.readiness.completeAt("inbox-item")        # -1: missing
      vm.load()
      pending.pendingItemDetails[2](failure[InboxItemDetail]("the hub is restarting"))
      marks.add vm.readiness.completeAt("inbox-item")        # -1: failed
      vm.load()
      clock.advance(5)
      pending.pendingItemDetails[3](success(detail))
      marks.add vm.readiness.completeAt("inbox-item")
      vm.dispose()
      disposeRoot()
    check marks == @[-1'i64, 15, 15, -1, -1, -1, 5]

suite "the answer form":
  test "validation: an empty answer, no option chosen, a confirmation undecided; nothing is sent":
    createRoot proc(disposeRoot: proc()) =
      let (source, question) = pageOf("question")
      check not question.submit()
      check question.validation.val == EmptyResponseText
      let (_, multi) = pageOf("question-multi")
      check not multi.submit()
      check multi.validation.val == SelectOptionText
      let (_, confirmation) = pageOf("question-confirmation")
      check not confirmation.submit()
      check confirmation.validation.val == DecideText
      let (_, feedback) = pageOf("feedback")
      feedback.setText("short")
      check not feedback.submit()
      check feedback.validation.val == "Response must be at least 10 characters"
      check source.record.len == 0
      check question.phase == ppIdle
      question.dispose()
      multi.dispose()
      confirmation.dispose()
      feedback.dispose()
      disposeRoot()

  test "an expired feedback request shows the badge, and a submission to it is refused with the message":
    let clock = newFakeAsyncContext()
    clock.nowMs = InboxT0
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let (source, expired) = pageOf("feedback-expired")
      check expired.isExpired(InboxT0)
      check expired.expiredBadge(InboxT0) == ExpiredBadge
      expired.setText("No, leave it out of the notes.")
      check not expired.submit()
      check expired.validation.val == ExpiredText
      check source.record.len == 0
      let (_, live) = pageOf("feedback")
      check live.expiredBadge(InboxT0) == ""
      check live.expiredBadge(InboxT0 + 3_600_000) == ExpiredBadge
      expired.dispose()
      live.dispose()
      disposeRoot()

  test "an answer goes to the scripted seam once, with what the form holds":
    createRoot proc(disposeRoot: proc()) =
      let (source, multi) = pageOf("question-multi")
      multi.toggleChoice("eu-west")
      multi.toggleChoice("ap-south")
      multi.toggleChoice("eu-west")
      check multi.choices.val == @["ap-south"]
      check multi.submit()
      check multi.phase == ppAnswered
      check multi.phaseText == AnswerSentText
      let (_, single) = pageOf("question-single")
      single.toggleChoice("sqlite")
      single.toggleChoice("rocks")
      check single.choices.val == @["rocks"]
      let (endedSource, ended) = pageOf("ended-turn")
      ended.setText("Now add a test for the logger.")
      check ended.submit()
      check source.record == @["answer-question session=" & sessionIdOf(1) &
        " item=inbox-item-question-multi request=q-14 choices=ap-south"]
      # An ended turn is answered with the next instruction.
      check endedSource.record == @["send-instruction session=" & sessionIdOf(2) &
        " item=inbox-item-ended-turn text=\"Now add a test for the logger.\""]
      check ended.tracker.entryOf("item::" & EndedTurnItem).action.kind == oaSendInstruction
      multi.dispose()
      single.dispose()
      ended.dispose()
      disposeRoot()

  test "submitting, then answered or failed, as the source answers":
    createRoot proc(disposeRoot: proc()) =
      let (source, question) = pageOf("question")
      source.script.setRule(oaAnswerQuestion, neverAnswered())
      question.setText("Keep the old order behind a flag.")
      check question.submit()
      check question.phase == ppSubmitting
      check question.phaseText == SubmittingText
      # One action in flight per item: a second press sends nothing.
      check not question.submit()
      check source.record.len == 1
      source.script.settle(0, ok = false, reason = "the session ended")
      check question.phase == ppFailed
      check question.phaseText == AnswerFailedText & ": the session ended"
      source.script.setRule(oaAnswerQuestion, confirmed())
      check question.submit()
      check question.phase == ppAnswered
      check source.record.len == 2
      question.dispose()
      disposeRoot()

  test "the page's buttons: a permission option, a draft, a login cancelled, a priority":
    createRoot proc(disposeRoot: proc()) =
      let (source, permission) = pageOf("permission")
      check not permission.choosePermission("allow_forever")
      check permission.validation.val == "Unknown option: allow_forever"
      check permission.choosePermission("reject_once")
      let (draftSource, draft) = pageOf("draft")
      check draft.sendDraft()
      let (loginSource, login) = pageOf("login")
      check login.cancelLogin()
      check login.setPriority(ipUrgent)
      check source.record == @[
        "decide-permission session=" & sessionIdOf(3) &
          " item=inbox-item-permission request=perm-31 decision=reject_once"]
      # The draft on a feedback request is that request's response, named by
      # the feedback's own id (a session-level request id would leave the
      # route without one).
      check draftSource.record.len == 1
      check draftSource.record[0].startsWith("respond-feedback session=" & sessionIdOf(4) &
        " task=")
      check " item=inbox-item-feedback request=" & draft.detail.feedback.id & " " in
        draftSource.record[0]
      check draft.detail.feedback.id.len > 0
      check draftSource.record[0].endsWith(
        " text=\"The route cache, the schema migration and the logging clean-up.\"")
      check loginSource.record == @[
        "cancel-login session=" & sessionIdOf(5) & " item=inbox-item-login request=login-51",
        "set-priority session=" & sessionIdOf(5) & " priority=urgent"]
      permission.dispose()
      draft.dispose()
      login.dispose()
      disposeRoot()

suite "secrets":
  test "a sudo password reaches the seam once and is never recorded, published or kept":
    createRoot proc(disposeRoot: proc()) =
      let (source, sudo) = pageOf("sudo")
      sudo.setPassword("correct horse")
      check sudo.passwordSet.val
      check sudo.decideApproval("sudo-71", adApprove)
      check source.record == @["decide-approval session=" & sessionIdOf(7) &
        " item=inbox-item-sudo request=sudo-71 decision=approve scope=sudo secret supplied"]
      check "correct horse" notin source.describeRecord
      check not sudo.passwordSet.val
      # The tracker keeps the action without it.
      check not sudo.tracker.entryOf("item::inbox-item-sudo").action.password.isSet
      # A denial carries no password; the second approval is still queued.
      check sudo.decideApproval("sudo-72", adDeny)
      check "secret" notin source.record[1]
      check not sudo.decideApproval("sudo-99", adApprove)
      sudo.dispose()
      disposeRoot()

  test "a sudo password is dropped once its action is sent, and on hide, reset and dispose":
    # The receipt never arrives, so the answer callback that used to forget
    # the password never runs. The two queued sudo requests share an item,
    # and one action per item is in flight, so this page's item id is
    # cleared and each request is its own target: the second approval is
    # sent while the first is still outstanding, and must carry no password.
    # Hiding the page, a source reset and disposing it drop a password that
    # was typed and not yet sent.
    createRoot proc(disposeRoot: proc()) =
      proc carriesNoSecret(source: ScriptedActionSource; vm: InboxItemVM;
                           requestId: string): bool =
        let before = source.record.len
        vm.decideApproval(requestId, adApprove) and
          source.record.len == before + 1 and "secret" notin source.record[^1]

      let (source, sudo) = pageOf("sudo")
      source.script.setRule(oaDecideApproval, neverAnswered())
      sudo.item.id = ""
      sudo.setPassword("x")
      check sudo.passwordSet.val
      check sudo.decideApproval("sudo-71", adApprove)
      check "secret supplied" in source.record[0]
      check "x" notin source.describeRecord
      check not sudo.passwordSet.val
      check carriesNoSecret(source, sudo, "sudo-72")

      let (hiddenSource, hidden) = pageOf("sudo")
      hiddenSource.script.setRule(oaDecideApproval, neverAnswered())
      hidden.setPassword("x")
      hidden.setVisible(false)
      check not hidden.passwordSet.val
      check carriesNoSecret(hiddenSource, hidden, "sudo-71")

      let (resetSource, resetVm) = pageOf("sudo")
      resetSource.script.setRule(oaDecideApproval, neverAnswered())
      resetVm.setPassword("x")
      discard resetSource.resetSubscribers.broadcast(
        success(StreamReset(reason: "the source started over")))
      check not resetVm.passwordSet.val
      check carriesNoSecret(resetSource, resetVm, "sudo-71")

      let (goneSource, gone) = pageOf("sudo")
      goneSource.script.setRule(oaDecideApproval, neverAnswered())
      gone.setPassword("x")
      gone.dispose()
      check not gone.passwordSet.val
      check carriesNoSecret(goneSource, gone, "sudo-71")

      sudo.dispose()
      hidden.dispose()
      resetVm.dispose()
      disposeRoot()

  test "a press the tracker refuses keeps the password for the retry, and a late answer leaves it":
    # One action per item is in flight: while the first approval's receipt
    # is outstanding, a second press on the same item is refused and sends
    # nothing, so the password typed for it stays on the page. The first
    # action's answer arriving afterwards does not take it either; the
    # retry carries it and drops it.
    createRoot proc(disposeRoot: proc()) =
      let (source, sudo) = pageOf("sudo")
      source.script.setRule(oaDecideApproval, neverAnswered())
      sudo.setPassword("x")
      check sudo.decideApproval("sudo-71", adApprove)
      check not sudo.passwordSet.val
      sudo.setPassword("y")
      check not sudo.decideApproval("sudo-72", adApprove)
      check source.record.len == 1
      check sudo.passwordSet.val
      source.script.settle(0, true)
      check sudo.passwordSet.val
      source.script.setRule(oaDecideApproval, confirmed())
      check sudo.decideApproval("sudo-72", adApprove)
      check source.record.len == 2
      check "request=sudo-72" in source.record[1]
      check "secret supplied" in source.record[1]
      check not sudo.passwordSet.val
      # Control: a denial carries no password whatever is typed.
      sudo.item.id = ""
      sudo.setPassword("z")
      check sudo.decideApproval("sudo-71", adDeny)
      check source.record.len == 3
      check "decision=deny" in source.record[2]
      check "secret" notin source.record[2]
      sudo.dispose()
      disposeRoot()

suite "no write reaches anything but the seam":
  test "a source without actions answers that it does not provide them, and the page shows the press failed":
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("question")
      let source = newStandInDataSource(standInSourceParams(label = "no actions",
                                                            over = f.source,
                                                            noActions = true))
      let vm = newInboxItemVM(source, f.item, f.sessionId)
      vm.load()
      vm.setText("Keep it.")
      check vm.submit()
      check vm.phase == ppFailed
      check vm.phaseText == AnswerFailedText &
        ": the data source 'no actions' does not provide operator actions"
      vm.dispose()
      disposeRoot()

  test "the prototypes' viewmodel and source modules import no transport":
    # The import statements of every module under `agent_harbor/` (listed
    # from the directory at compile time, so a new module is scanned
    # without being named here), each statement joined across its lines.
    # Positive controls first: the scan sees a transport in each form an
    # import can take.
    const Transports = ["httpclient", "asynchttpserver", "asyncnet", "net", "nativesockets",
                        "nim_agent_harbor", "websocket", "websockets", "ws", "jsfetch",
                        "puppy", "curly"]
    proc transportImports(text: string): seq[string] =
      var statement = ""
      var depth = 0
      for line in text.splitLines:
        let t = line.strip
        if statement.len == 0:
          if not (t.startsWith("import ") or t.startsWith("from ") or
                  t.startsWith("include ")):
            continue
        statement.add " " & t
        depth += t.count('[') - t.count(']')
        if depth > 0 or t.endsWith(","): continue
        var words: seq[string]
        for w in statement.split({' ', ',', '/', '[', ']', '.', '"'}):
          if w.len > 0: words.add w
        for word in Transports:
          if word in words:
            result.add statement.strip
            break
        statement = ""
        depth = 0
    check transportImports("import std/[json, strutils]\nimport std/httpclient\n") ==
      @["import std/httpclient"]
    check transportImports("import std/[json,\n  net, strutils]\n").len == 1
    check transportImports("import nim_agents/agent_harbor/[inbox,\n  fleet_fold]\n" &
                           "from nim_agent_harbor/client import get\n").len == 1
    check transportImports("## nothing here imports a network client\nimport std/json\n").len == 0
    const dir = currentSourcePath().parentDir.parentDir /
      "src/nim_agents_isonim_viewmodels/agent_harbor"
    const modules = block:
      var found: seq[(string, string)]
      for (kind, path) in staticWalkDir(dir):
        if kind == staticos.pcFile and path.endsWith(".nim"):
          found.add (path.extractFilename, staticRead(path))
      found
    var names: seq[string]
    for (name, _) in modules: names.add name
    checkpoint $names
    # The modules a P3 view or story loads its writes through are among them.
    for required in ["action_tracker.nim", "scripted_actions.nim", "changes_vm.nim",
                     "inbox_vm.nim", "inbox_item_vm.nim", "inbox_playback.nim",
                     "playback_source.nim", "synthetic_changes.nim",
                     "synthetic_inbox.nim", "data_source.nim", "fixture_source.nim"]:
      check required in names
    check modules.len >= 28
    # The live data sources are the deliberate transport users: the network
    # side of the seam every other module here reads through. `live_source.nim`
    # (CTF-M3) is native only; `node_follower.nim` (D92, a desktop app's main
    # process) is JavaScript on Node only. Each is exempt by name, and checked
    # to be what the exemption says (it imports a transport and refuses the
    # other backend), so the exemption cannot hide a new transport user or
    # outlive the module it names. The window's half, `host_fed_source.nim`,
    # is not exempt: it imports no transport.
    const TransportUsers = [("live_source.nim", "when defined(js):"),
                            ("node_follower.nim", "when not defined(js):")]
    for (user, _) in TransportUsers:
      check user in names
    for (name, text) in modules:
      checkpoint name
      check text.len > 0
      var refusal = ""
      for (user, guard) in TransportUsers:
        if user == name: refusal = guard
      if refusal.len > 0:
        check transportImports(text).len > 0
        check refusal in text and "{.error:" in text
      else:
        check transportImports(text).len == 0

suite "the viewing heartbeat":
  test "sent while the page is visible, every twenty seconds, and never after it is left":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let (source, vm) = pageOf("question")
      clock.advance(60_000)
      check vm.heartbeats == 0          # not shown yet
      vm.setVisible(true)
      check vm.heartbeats == 1
      clock.advance(19_999)
      check vm.heartbeats == 1
      clock.advance(1)
      check vm.heartbeats == 2
      clock.advance(40_000)
      check vm.heartbeats == 4
      vm.setVisible(false)
      clock.advance(120_000)
      check vm.heartbeats == 4
      check source.record.len == 4
      check source.record[0] == "mark-viewing session=" & sessionIdOf(1)
      # Shown again, then disposed while shown: it stops with the page.
      vm.setVisible(true)
      check vm.heartbeats == 5
      vm.dispose()
      clock.advance(120_000)
      check vm.heartbeats == 5
      check source.record.len == 5
      disposeRoot()

  test "an inbox's page beats only while the host shows it":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(inboxFixture("populated"))
      let inbox = newInboxVM(source, showPages = true)
      inbox.load()
      check inbox.next()
      clock.advance(60_000)
      check inbox.page.heartbeats == 0
      inbox.setPagesVisible(true)
      clock.advance(20_000)
      check inbox.page.heartbeats == 2
      let first = inbox.page
      check inbox.next()          # a new page; the old one stops
      check first.heartbeats == 2
      check not first.isVisible
      check inbox.page.heartbeats == 1
      clock.advance(20_000)
      check first.heartbeats == 2
      check inbox.page.heartbeats == 2
      inbox.dispose()
      disposeRoot()

type RecordingSource = ref object of AgentHarborDataSource
  detail: InboxItemDetail
  sent: seq[OperatorAction]
  decides: bool  ## whether it decides approval requests (a decider is installed)
  hold: bool     ## keep each answer until the test gives it (`held`)
  held: seq[ActionCallback]

method decidesApprovalRequests(source: RecordingSource): bool = source.decides

method loadInboxItemDetail(source: RecordingSource; item: InboxItemRef;
                           done: ItemDetailCallback) =
  done(success(source.detail))

method submitAction(source: RecordingSource; action: OperatorAction;
                    done: ActionCallback) =
  source.sent.add action
  if source.hold:
    source.held.add done
    return
  done(success(ActionReceipt(action: action, message: "recorded")))

suite "an agent's approval request (CTF-M13)":
  test "is shown, handed off to Agent Harbor, and never decided here":
    # An approval request needs Agent Harbor's person credential
    # (APR-AREQ6), which CodeTracer does not hold: its card shows the request
    # and hands off to Agent Harbor's own UI (manager direction, 2026-12-01,
    # until the operator decides otherwise).
    let detail = InboxItemDetail(itemId: "item-approval", sessionId: "s-approval",
      kind: ikPermissionGate, approvals: @[
        ApprovalRequest(requestId: "12", scope: asRequest,
          category: "publication.approve", summary: "Send the release note",
          status: "pending"),
        ApprovalRequest(requestId: "sudo-1", scope: asSudo,
          command: "systemctl restart relay", reason: "load the new limit")])
    let source = RecordingSource(label: "recording", detail: detail)
    var subject, purpose, handoff, noHandoff, validation = ""
    var decided, sudoDecided = false
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxItemVM(source, InboxItemRef(id: "item-approval"),
                              "s-approval")
      vm.load()
      subject = vm.detail.approvals[0].approvalSubject
      purpose = vm.detail.approvals[0].approvalPurpose
      handoff = vm.approvalHandoff("12")
      noHandoff = vm.approvalHandoff("sudo-1")
      decided = vm.decideApproval("12", adApprove)
      validation = vm.validation.val
      sudoDecided = vm.decideApproval("sudo-1", adDeny)
      vm.dispose()
      disposeRoot()
    check subject == "Send the release note"
    check purpose == "publication.approve, pending"
    check handoff == "agent-harbor://task/s-approval"
    check noHandoff == ""            # a sudo approval is decided here
    check not decided
    check "Agent Harbor" in validation
    check sudoDecided
    check source.sent.len == 1
    check source.sent[0].scope == asSudo

suite "an approval request decided by an enrolled front-end (CTF-M13 (d))":
  # A source whose host supplied a decider (agent-harbor APR-AREQ12: the host
  # runs `ah approvals decide` as an enrolled front-end) decides an agent's
  # approval request from the card: Approve, or Reject with a reason. A
  # source without one keeps the hand-off above.
  proc approvalDetail(): InboxItemDetail =
    InboxItemDetail(itemId: "item-approval", sessionId: "s-approval",
      kind: ikPermissionGate, approvals: @[
        ApprovalRequest(requestId: "12", scope: asRequest,
          category: "publication.approve", summary: "Send the release note",
          status: "pending"),
        ApprovalRequest(requestId: "sudo-1", scope: asSudo,
          command: "systemctl restart relay", reason: "load the new limit")])

  test "with a decider: approve, and reject with a reason, go out as the request's verdict":
    let source = RecordingSource(label: "recording", detail: approvalDetail(),
                                 decides: true)
    var canRequest, canSudo, approved, rejectedBare, rejected = false
    var bareValidation = ""
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxItemVM(source, InboxItemRef(id: "item-approval",
                                                   server: "fleet"), "s-approval")
      vm.load()
      canRequest = vm.canDecideApprovalRequest("12")
      canSudo = vm.canDecideApprovalRequest("sudo-1")
      approved = vm.decideApprovalRequest("12", approve = true)
      rejectedBare = vm.decideApprovalRequest("12", approve = false, reason = "  ")
      bareValidation = vm.validation.val
      rejected = vm.decideApprovalRequest("12", approve = false,
                                          reason = "not this vendor")
      vm.dispose()
      disposeRoot()
    check canRequest
    check not canSudo                 # a sudo approval has its own buttons
    check approved
    check not rejectedBare            # a rejection needs a reason
    check "reason" in bareValidation
    check rejected
    check source.sent.len == 2
    check source.sent[0].scope == asRequest
    check source.sent[0].requestId == "12"
    check source.sent[0].decision == "approve"
    check source.sent[0].itemId == "item-approval"
    check source.sent[0].server == "fleet"
    check source.sent[1].decision == "reject"
    check source.sent[1].text == "not this vendor"

  test "without a decider: nothing is decided, and the card keeps the hand-off":
    let source = RecordingSource(label: "recording", detail: approvalDetail())
    var can, decided = false
    var validation, handoff = ""
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxItemVM(source, InboxItemRef(id: "item-approval"), "s-approval")
      vm.load()
      can = vm.canDecideApprovalRequest("12")
      decided = vm.decideApprovalRequest("12", approve = true)
      validation = vm.validation.val
      handoff = vm.approvalHandoff("12")
      vm.dispose()
      disposeRoot()
    check not can
    check not decided
    check "Agent Harbor" in validation
    check handoff == "agent-harbor://task/s-approval"
    check source.sent.len == 0

  test "the page says the person is being asked, then what came of it":
    let source = RecordingSource(label: "recording", detail: approvalDetail(),
                                 decides: true, hold: true)
    var asking, approved, refusedText = ""
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxItemVM(source, InboxItemRef(id: "item-approval"), "s-approval")
      vm.load()
      check vm.decideApprovalRequest("12", approve = true)
      asking = vm.phaseText
      source.held[0](success(ActionReceipt(action: source.sent[0])))
      approved = vm.phaseText
      check vm.decideApprovalRequest("12", approve = false, reason = "no")
      var refusal = failure[ActionReceipt]("not confirmed: polkit did not authenticate you")
      refusal.value.action = source.sent[1]
      source.held[1](refusal)
      refusedText = vm.phaseText
      vm.dispose()
      disposeRoot()
    check asking == ApprovalConfirmingText
    check approved == ApprovalApprovedText
    check refusedText == ApprovalNotDecidedText &
      ": not confirmed: polkit did not authenticate you"

  test "only a known approval request is decided":
    let source = RecordingSource(label: "recording", detail: approvalDetail(),
                                 decides: true)
    var unknown, sudo = true
    var validation = ""
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxItemVM(source, InboxItemRef(id: "item-approval"), "s-approval")
      vm.load()
      unknown = vm.decideApprovalRequest("99", approve = true)
      validation = vm.validation.val
      sudo = vm.decideApprovalRequest("sudo-1", approve = true)
      vm.dispose()
      disposeRoot()
    check not unknown
    check "99" in validation
    check not sudo
    check source.sent.len == 0

proc feedbackDue(expiresAtMs: int64): RecordingSource =
  ## A source serving one feedback request whose deadline is `expiresAtMs`.
  RecordingSource(label: "recording", detail: InboxItemDetail(
    itemId: "item-feedback", sessionId: "s-feedback", kind: ikAsyncFeedback,
    feedback: FeedbackRequest(id: "fb-1", taskId: "t-1",
                              feedbackType: ftQuestion,
                              expiresAtMs: expiresAtMs)))

suite "one clock: nim-everywhere's":
  test "one fake clock moves a page's readiness marks and its heartbeat":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let f = itemFixture("question")
    var detail: InboxItemDetail
    f.source.loadInboxItemDetail(f.item, proc(answer: DataResult[InboxItemDetail]) =
      detail = answer.value)
    var shownAt: int64
    var beats: seq[int]
    createRoot proc(disposeRoot: proc()) =
      let pending = newPendingDataSource()
      let vm = newInboxItemVM(pending, f.item, f.sessionId)
      vm.load()
      clock.advance(15)
      pending.pendingItemDetails[0](success(detail))
      shownAt = vm.readiness.completeAt("inbox-item")
      vm.setVisible(true)
      beats.add vm.heartbeats
      clock.advance(ViewingHeartbeatMs - 1)
      beats.add vm.heartbeats
      clock.advance(1)
      beats.add vm.heartbeats
      clock.advance(2 * ViewingHeartbeatMs)
      beats.add vm.heartbeats
      vm.dispose()
      clock.advance(2 * ViewingHeartbeatMs)
      beats.add vm.heartbeats
      disposeRoot()
    check shownAt == 15
    check beats == @[1, 1, 2, 4, 4]

  test "an inbox's pages, built with no clock, beat on the installed one":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(inboxFixture("populated"))
      let inbox = newInboxVM(source, showPages = true)
      inbox.load()
      check inbox.next()
      inbox.setPagesVisible(true)
      check inbox.page.heartbeats == 1
      clock.advance(ViewingHeartbeatMs)
      check inbox.page.heartbeats == 2
      inbox.setPagesVisible(false)
      clock.advance(ViewingHeartbeatMs)
      check inbox.page.heartbeats == 2
      inbox.dispose()
      disposeRoot()

  test "submit without a moment judges expiry at the fake clock's":
    let clock = newFakeAsyncContext()
    clock.nowMs = InboxT0
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let (source, expired) = pageOf("feedback-expired")
      expired.setText("No, leave it out of the notes.")
      check not expired.submit()
      check expired.validation.val == ExpiredText
      check source.record.len == 0
      let (live, open) = pageOf("feedback")
      open.setText("Yes, keep it in the release notes.")
      check open.submit()
      check open.validation.val == ""
      check live.record.len == 1
      expired.dispose()
      open.dispose()
      disposeRoot()

  test "with no fake clock installed, submit judges expiry at the host's clock":
    # The production default, so this case reads the host's wall clock; the
    # two deadlines are a century apart, so no run can fall between them.
    check currentFakeContext().isNil
    let past = feedbackDue(978_307_200_000'i64)      # 2001-01-01T00:00:00Z
    let future = feedbackDue(4_102_444_800_000'i64)  # 2100-01-01T00:00:00Z
    var refused, accepted: bool
    var refusal: string
    createRoot proc(disposeRoot: proc()) =
      let late = newInboxItemVM(past, InboxItemRef(id: "item-feedback"), "s-feedback")
      late.load()
      late.setText("Keep it.")
      refused = not late.submit()
      refusal = late.validation.val
      let early = newInboxItemVM(future, InboxItemRef(id: "item-feedback"), "s-feedback")
      early.load()
      early.setText("Keep it.")
      accepted = early.submit()
      late.dispose()
      early.dispose()
      disposeRoot()
    check refused
    check refusal == ExpiredText
    check past.sent.len == 0
    check accepted
    check future.sent.len == 1
