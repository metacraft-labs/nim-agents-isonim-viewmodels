## The cases of `tests/test_node_follower_credential.nim`, which compiles this
## file for Node, runs it and reads its report. That file says what is under
## test and why no Agent Harbor server is needed.

when not defined(js):
  {.error: "node_follower_credential_probe runs on Node".}

import std/[asyncjs, strutils, unittest]
import nim_agents_isonim_viewmodels/agent_harbor/[host_messages, node_follower]

proc waitMs(ms: int): Future[void] {.importjs: "new Promise(r => setTimeout(r, #))".}

proc answerFor(base, body: string;
    path = "/api/v1/sessions/s1/sudo-approvals/7/decision"): Future[string] {.async.} =
  var answers: seq[string]
  let follower = newNodeHarborFollower(base, proc(m: HostMessage) =
    if m.kind == hmActionAnswer: answers.add m.text)
  follower.sendAction(HostActionRequest(id: 1, httpMethod: "POST",
    path: path, body: body,
    what: "sudo decision"))
  var waited = 0
  while answers.len == 0 and waited < 5000:
    await waitMs(50); waited += 50
  follower.close()
  return (if answers.len > 0: answers[0] else: "")

type Redirector = ref object
  port: int
  served: int
  status: int   ## what every request is answered
proc startRedirector(r: Redirector; ready: proc()) {.importjs: """
  ((r, ready) => {
    const srv = require('http').createServer((req, res) => {
      // Count only the action's POST: the follower also opens its feed (GET).
      if (req.method === 'POST') r.served += 1;
      req.resume();
      req.on('end', () => {
        res.writeHead(r.status, {Location: 'http://harbor.invalid/api/v1/x', 'Content-Length': '0'});
        res.end();
      });
    });
    r.server = srv;
    srv.listen(0, '127.0.0.1', () => { r.port = srv.address().port; ready(); });
  })(#, #)""".}
proc stopRedirector(r: Redirector) {.importjs: "#.server.close()".}

proc main() {.async.} =
  suite "a window's credential goes only to a safe destination":
    test "a sudo password to plain http on a remote host is refused unsent":
      let a = await answerFor("http://harbor.invalid",
        """{"decision": {"action": "allow"}, "credential": "hunter2"}""")
      check a.contains("refused to send the operator's credential")
      check a.contains("harbor.invalid")
      check not a.contains("hunter2")
    test "a server URL that only starts like loopback is refused unsent":
      let a = await answerFor("http://127.0.0.1:80@harbor.invalid",
        """{"decision": {"action": "allow"}, "credential": "hunter2"}""")
      check a.contains("refused to send the operator's credential")
      check a.contains("harbor.invalid")
      check not a.contains("hunter2")
    test "a server URL without a scheme is refused unsent":
      let a = await answerFor("//harbor.invalid",
        """{"decision": {"action": "allow"}, "credential": "hunter2"}""")
      check a.contains("refused to send the operator's credential")
    test "a decision without a credential is not held to it":
      let a = await answerFor("http://harbor.invalid",
        """{"decision": {"action": "deny"}}""")
      check a.contains("was not answered")   # it was sent, and found no server
      check not a.contains("refused to send the operator's credential")

proc redirectCase() {.async.} =
  let r = Redirector(status: 302)
  var up = false
  r.startRedirector(proc() = up = true)
  var waited = 0
  while not up and waited < 5000:
    await waitMs(20); waited += 20
  suite "a window's credential never follows a redirect":
    test "a sudo password is not sent on by a 302 or a 307":
      # 307 has the client send the same method and body on.
      for status in [302, 307]:
        r.status = status
        r.served = 0
        let a = await answerFor("http://127.0.0.1:" & $r.port,
          """{"decision": {"action": "allow"}, "credential": "hunter2"}""")
        check a.contains("redirect (" & $status & ")")
        check not a.contains("hunter2")
        check r.served == 1
    test "a path that names another host is refused unsent":
      r.served = 0
      for path in ["//harbor.invalid/x", "@harbor.invalid/api/v1/sessions/x",
                   "http://harbor.invalid/api/v1/sessions/x"]:
        let a = await answerFor("http://127.0.0.1:" & $r.port,
          """{"decision": {"action": "allow"}, "credential": "hunter2"}""", path)
        check a.contains("was not sent: ")
        check not a.contains("hunter2")
      check r.served == 0
  r.stopRedirector()

proc all() {.async.} =
  await main()
  await redirectCase()

discard all()
