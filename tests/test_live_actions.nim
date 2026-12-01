## The operator's actions through `LiveDataSource.submitAction` against a
## real, private Agent Harbor server (CTF-M13 slice (a), the transport).
##
## No mocks: each case starts `ah server start` through nim-agent-harbor's
## `testing/real_server` (fresh state, loopback, its own API key), creates a
## probe session through the client a front-end uses, and submits actions
## through the source. The source sends each on a worker thread; the test is
## the host and calls `pump()`, as a UI loop does.
##
## What the source must do with an action:
##
## - send it to the route `routeOf` names and answer from `pump()`, never
##   inside `submitAction` itself;
## - answer a refusal as a failure carrying the server's reason, never as
##   success (agent-harbor `specs/Agent-Question-Automation.md` AQA-AREQ1-3),
##   and a refusal for something the server does not have (404) as
##   `missing`;
## - answer an action it does not send as a failure naming it;
## - keep the operator's password out of its receipt and its errors.
##
## A probe session never asks a question and has ended before the first
## action, so the answer cases here are the refusals; an accepted answer
## needs a live session held on a question, which a private test server
## cannot run yet (reported to Agent Harbor's owners 2026-12-01).
##
## When no `ah` binary is available every case fails with the reason printed:
## a skipped suite would read as a pass. Native only.

import std/[monotimes, os, strutils, times, unittest]
import nim_everywhere
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents/agent_harbor/operator_actions
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import ./support/session_end

const apiKey = "viewmodels-live-actions-key"

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir)) == 0
  doAssert execShellCmd("git -C " & quoteShell(dir) &
    " -c user.name=live -c user.email=live@example.invalid" &
    " commit -q --allow-empty -m init") == 0

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc endedSession(server: RealServer): string =
  ## A probe session that has ended.
  let repoDir = server.root / "repo"
  if not dirExists(repoDir): gitRepo(repoDir)
  let created = server.creator.createTask(probeTask(repoDir, "actions probe"))
  doAssert created.sessionIds.len == 1
  result = created.sessionIds[0]
  doAssert server.creator.waitForEnd(result)

type Answer = object
  answered, inCall: bool
  result: DataResult[ActionReceipt]

proc submit(source: LiveDataSource; action: OperatorAction): Answer =
  ## Submits `action` and pumps until it is answered (at most 30 s).
  var answer = Answer()
  var calling = true
  source.submitAction(action, proc(got: DataResult[ActionReceipt]) =
    answer.answered = true
    answer.inCall = calling
    answer.result = got)
  calling = false
  let deadline = getMonoTime() + initDuration(seconds = 30)
  while not answer.answered and getMonoTime() < deadline:
    discard source.pump()
    sleep(20)
  answer

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    fail()
  else:
    body

suite "LiveDataSource.submitAction against a real server":
  test "actions reach the server and answer from pump; refusals are failures":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.endedSession()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()

      # The viewing heartbeat is accepted.
      let viewing = source.submit(markViewing(id))
      check viewing.answered
      check not viewing.inCall
      check viewing.result.ok
      check viewing.result.value.action.kind == oaMarkViewing

      # An answer to a question the session is not held on: refused, with the
      # server's reason, and not as a missing thing.
      let notHeld = source.submit(answerQuestion(id, id & ":native-question:1",
        text = "yes"))
      check notHeld.answered
      check not notHeld.inCall
      check not notHeld.result.ok
      check "question_not_held" in notHeld.result.error
      check not notHeld.result.missing

      # A prompt to a session that has ended is not delivered: refused.
      let prompt = source.submit(sendInstruction(id, "a follow-up"))
      check prompt.answered
      check not prompt.result.ok
      check prompt.result.error.len > 0

      # A sudo decision with the operator's password, on a session with no
      # broker: refused as missing (404), the password nowhere in the answer.
      let sudo = source.submit(decideApproval(id, "1", adApprove,
        password = "hunter2"))
      check sudo.answered
      check not sudo.result.ok
      check sudo.result.missing
      check "hunter2" notin sudo.result.error

      # A session the server does not have: missing.
      let unknown = source.submit(stopSession("no-such-session"))
      check unknown.answered
      check not unknown.result.ok
      check unknown.result.missing

      # Stop is accepted; the receipt carries the action as sent.
      let stop = source.submit(stopSession(id))
      check stop.answered
      check stop.result.ok
      check stop.result.value.action.kind == oaStopSession
      check stop.result.value.action.sessionId == id

  test "a receipt forgets the operator's password":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      # Refused by the server (no such session), so the receipt is the
      # failure's; what the source keeps of the action must not hold it
      # either way, which `$` shows only as `secret supplied`.
      let answer = source.submit(decideApproval("no-such-session", "1",
        adDeny, password = "hunter2"))
      check answer.answered
      check "hunter2" notin answer.result.error
      check not answer.result.value.action.password.isSet

  test "without credentials an action is refused":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl)
      defer: source.close()
      let answer = source.submit(stopSession("any"))
      check answer.answered
      check not answer.result.ok
      check "401" in answer.result.error

  test "an action the source does not send is a failure naming it, from pump":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      let answer = source.submit(launchTask("new work", @[("repository", "r")]))
      check answer.answered
      check not answer.inCall
      check not answer.result.ok
      check $oaLaunchTask in answer.result.error

  test "a closed source answers at once that it is closed":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      source.close()
      var answered = false
      var error = ""
      source.submitAction(stopSession("any"), proc(got: DataResult[ActionReceipt]) =
        answered = true
        error = got.error)
      check answered
      check "closed" in error
