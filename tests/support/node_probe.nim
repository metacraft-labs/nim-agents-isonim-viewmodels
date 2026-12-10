## tests/support/node_probe.nim -- runs `tests/probes/node_follower_probe.nim`
## on Node, standing in for a desktop app's main process, for the tests of
## `NodeHarborFollower` (`test_node_follower`, `test_node_follower_inbox`).
##
## `compileProbe` builds the probe for Node once; `startProbePiped` starts it
## over a server, and the follower's messages are read back as the text IPC
## carries (`messages`), so a test reads exactly what a window receives.
## Native (the test); the probe is JavaScript.

import std/[json, monotimes, os, osproc, streams, strutils, times]
import nim_agents_isonim_viewmodels/agent_harbor/host_messages

const
  SelfSource = currentSourcePath()
  CompilerAtBuild = getCurrentCompilerExe()
  ProbeRel = "tests/probes/node_follower_probe.nim"
  SiblingSources = ["nim-agents", "nim-agent-harbor", "nim-acp",
                    "nim-everywhere", "isonim"]
    ## The `--path:` siblings the Justfile passes.

let
  root = SelfSource.parentDir.parentDir.parentDir
  nimExe = if fileExists(CompilerAtBuild): CompilerAtBuild else: findExe("nim")
  nodeExe* = findExe("node")
    ## "" when no Node is on PATH (the tests that need it skip, saying so).
  workDir* = getTempDir() / ("vm-node-follower-" & $getCurrentProcessId())

proc compileProbe*(): string =
  ## The probe compiled for Node, or "" with the compiler's output printed.
  createDir(workDir)
  result = workDir / "node_follower_probe.js"
  var args = @["js", "-d:nodejs", "--hints:off", "--warnings:off",
               "--path:src"]
  for sibling in SiblingSources: args.add("--path:../" & sibling & "/src")
  args.add("--nimcache:" & (workDir / "nimcache"))
  args.add("-o:" & result)
  args.add(ProbeRel)
  let p = startProcess(nimExe, workingDir = root, args = args,
                       options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  if p.waitForExit() != 0 or not fileExists(result):
    echo output
    result = ""
  p.close()

var probeJs*: string
  ## The compiled probe, set by the test once (`compileProbe`).

type Probe* = object
  process: Process
  outFile: string

proc startProbePiped*(baseUrl, key: string; after = "";
                     readTimeoutMs = 30_000; followEnded = false;
                     finalSettleMs = -1; actionTimeoutMs = 30_000): Probe =
  result.outFile = workDir / ("out-" & $getMonoTime().ticks & ".jsonl")
  writeFile(result.outFile, "")
  result.process = startProcess(nodeExe, args = [probeJs, baseUrl,
    (if key.len > 0: key else: "-"), result.outFile, after, $readTimeoutMs,
    (if followEnded: "follow-ended" else: "-"),
    (if finalSettleMs >= 0: $finalSettleMs else: "-"), $actionTimeoutMs],
    options = {poStdErrToStdOut})

proc command*(probe: Probe; line: string) =
  probe.process.inputStream.write(line & "\n")
  probe.process.inputStream.flush()

proc stop*(probe: Probe) =
  try:
    probe.command("exit")
  except CatchableError:
    discard
  discard probe.process.waitForExit(5_000)
  probe.process.close()

proc lines*(probe: Probe): seq[JsonNode] =
  ## Every line the probe wrote so far, parsed.
  for line in readFile(probe.outFile).splitLines:
    if line.len > 0: result.add parseJson(line)

proc messages*(probe: Probe): seq[HostMessage] =
  ## The follower's messages so far, decoded as a window decodes them.
  for line in readFile(probe.outFile).splitLines:
    if line.len > 0 and not line.contains("\"probe\""):
      result.add decodeHostMessage(line)

proc waitFor*(probe: Probe; done: proc(messages: seq[HostMessage]): bool;
             seconds = 30): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    if done(probe.messages): return true
    sleep(50)
  false
