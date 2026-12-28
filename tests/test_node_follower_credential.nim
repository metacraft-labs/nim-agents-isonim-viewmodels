## `NodeHarborFollower.sendAction` sends a window's request with `fetch`, not
## through a client's transport, so it makes the credential check itself
## (nim-agent-harbor `credential_destination`): a request carrying the
## operator's credential is refused unsent, by name, unless the server is
## https, a loopback literal or a unix socket.
##
## The follower runs only on Node, so the cases are in
## `tests/probes/node_follower_credential_probe.nim`; this test compiles that
## probe, runs it on Node and requires every case of `Cases` to pass. Without
## `node` it fails.
##
## No Agent Harbor server is needed. The refused servers are
## `harbor.invalid` (RFC 6761: never resolves), so a request that slipped
## past the check would fail on DNS and be answered "was not answered", which
## the refusal cases reject. The redirect cases run a real loopback server
## (Node's `http`) that answers every request with a redirect to
## `http://harbor.invalid/`; the action must be refused naming the redirect,
## with exactly one POST reaching the server.
##
## Mutants this suite must catch: the check removed from `sendAction` ->
## "a sudo password to plain http on a remote host is refused unsent";
## redirects followed -> "a sudo password is not sent on by a 302 or a 307";
## the path check removed -> "a path that names another host is refused
## unsent".

import std/[os, osproc, strutils, unittest]
import ./support/node_probe

const Cases = [
  "a sudo password to plain http on a remote host is refused unsent",
  "a server URL that only starts like loopback is refused unsent",
  "a server URL without a scheme is refused unsent",
  "a decision without a credential is not held to it",
  "a sudo password is not sent on by a 302 or a 307",
  "a path that names another host is refused unsent"]

suite "a window's credential, sent by the follower on Node":
  doAssert nodeExe.len > 0, "no node on PATH: the follower runs only there"
  let js = compileProbe("tests/probes/node_follower_credential_probe.nim")
  doAssert js.len > 0, "the probe did not compile"
  let (report, code) = execCmdEx(quoteShellCommand([nodeExe,
    "--unhandled-rejections=strict", js]))

  test "the probe ends well and reports these cases and no other":
    checkpoint report
    check code == 0
    check "[FAILED]" notin report
    check report.count("[OK]") == Cases.len

  for name in Cases:
    test name:
      checkpoint report
      check "[OK] " & name & "\n" in report
