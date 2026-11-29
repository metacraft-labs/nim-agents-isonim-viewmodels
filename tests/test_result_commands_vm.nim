## The omnibox's result commands viewmodel (`ResultCommandsVM`) over its
## two seams -- the search providers of `/search` and Agent Harbor's
## input-command protocol: groups filling in as providers answer, a
## superseded query's rows dropped at once, a failing provider, nothing
## matching, `+N more` and a group alone, `/ah` from the discovery, a
## command by name and by alias, an unknown name, Agent Harbor
## unreachable, an extension's command listed, run and gone, rich rows and
## their text form, opening each kind of row, completions, the launcher's
## abilities, and answers after disposal.
##
## Test doubles: the seams' own implementations,
## `ScriptedSearchProvider` (rows computed from the text, held until
## released where a test needs a provider still searching) and
## `ScriptedCommandSource` (a discovery answer in Agent Harbor's documented
## shape, rows by command and text) -- what the prototype's stories use,
## because no live provider or Agent Harbor search is wired -- and one more,
## `HeldDiscoverySource`: that source with its discovery answers held until
## the test releases or fails them, the only way to have a discovery still
## out when it is asked again or the sheet is disposed (the scripted source
## answers its discovery at once). Every expectation is written out by hand.
## The data is invented (an upload client's retry work). The readiness
## marks run on `FakeAsyncContext`; nothing reads wall time.

import std/[strutils, unittest]
import isonim/core/[owner, batch, computation]
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents_isonim_viewmodels

const Discovery = """{"commands": [
  {"id": "search", "aliases": ["s"], "title": "Search sessions",
   "description": "Sessions whose prompt, messages or files match the text",
   "kind": "results", "source": "builtin"},
  {"id": "search-chats", "aliases": ["sc"], "title": "Search chats",
   "description": "Web chats whose history matches the text", "kind": "results",
   "source": "builtin"},
  {"id": "runbooks", "aliases": ["rb"], "title": "Search runbooks",
   "description": "Runbook sections that mention the text", "kind": "results",
   "source": "extension:runbook-index"}
]}"""

const Files = ["src/upload/retry.py", "src/upload/client.py", "tests/test_retry.py"]

proc fileRows(text: string): seq[ResultRow] =
  for f in Files:
    if f.matches(text):
      result.add ResultRow(id: f, kind: rkFile, title: f, location: f, source: "builtin")

proc symbolRows(text: string): seq[ResultRow] =
  for (name, line) in [("retry_once", 12), ("retry_with_jitter", 30), ("upload", 4)]:
    if name.matches(text):
      result.add ResultRow(id: name, kind: rkSymbol, title: name, subtitle: "function",
                           location: "src/upload/retry.py:" & $line, source: "builtin")

proc commandRows(command, text: string): seq[ResultRow] =
  case command
  of "search":
    for (id, title) in [("ses-1", "Retry uploads with jitter"), ("ses-2", "Retry downloads")]:
      if title.matches(text):
        result.add ResultRow(id: id, kind: rkSession, title: title,
                             subtitle: "upload-client · Codex · running",
                             url: "agent-harbor://task/" & id, source: "builtin",
                             html: "<p>2 tests passing</p>", trusted: true)
  of "runbooks":
    if "retry".matches(text):
      result.add ResultRow(id: "rb-1", kind: rkSpec, title: "Runbook: retrying uploads",
                           url: "https://runbooks.example.invalid/retrying-uploads",
                           source: "extension:runbook-index",
                           html: "<p>Steps</p><script>document.body.append('x')</script>")
  else: discard

type Fixture = object
  vm: ResultCommandsVM
  files, symbols: ScriptedSearchProvider
  harbor: ScriptedCommandSource
  opened: seq[(string, OpenTarget)]

proc fixture(unreachable = ""): ref Fixture =
  result = new Fixture
  let d = parseDiscovery(Discovery, [("runbook-index", "Runbook index")])
  doAssert d.ok
  result.harbor = newScriptedCommandSource(d.commands, commandRows)
  result.harbor.unreachable = unreachable
  result.files = newScriptedSearchProvider("files", "Files", fileRows)
  result.symbols = newScriptedSearchProvider("symbols", "Symbols", symbolRows)
  result.vm = newResultCommandsVM([SearchProvider(result.files), result.symbols,
                                   newAgentHarborSearchProvider(result.harbor)],
                                  result.harbor)
  result.vm.agents = @["Claude", "Codex", "Opencode"]
  result.vm.repositories = @["upload-client"]
  result.vm.files = @Files
  result.vm.workflows = @["test-retry", "record-failing-test"]
  result.vm.capabilities = @["research", "think", "stream"]
  let f = result
  result.vm.onOpen = proc(row: ResultRow; target: OpenTarget) =
    f.opened.add (row.id, target)

type
  HeldDiscoverySource = ref object of ScriptedCommandSource
    discoveries: seq[(string, DiscoveryCallback)]

method discover(s: HeldDiscoverySource; surface: string; done: DiscoveryCallback) =
  s.discoveries.add((surface, done))

proc answerDiscovery(s: HeldDiscoverySource; at: int) =
  ## Answers the discovery at `at` with the commands the source lists now.
  let (surface, done) = s.discoveries[at]
  procCall discover(ScriptedCommandSource(s), surface, done)

proc failDiscovery(s: HeldDiscoverySource; at: int; reason: string) =
  s.discoveries[at][1](failure[seq[InputCommand]](reason))

proc heldFixture(): (ResultCommandsVM, HeldDiscoverySource) =
  let d = parseDiscovery(Discovery, [("runbook-index", "Runbook index")])
  doAssert d.ok
  let harbor = HeldDiscoverySource(label: "held Agent Harbor commands",
                                   commands: d.commands, rowsFor: commandRows)
  (newResultCommandsVM([SearchProvider(newScriptedSearchProvider("files", "Files", fileRows))],
                       harbor), harbor)

proc ids(g: ShownGroup): seq[string] =
  for r in g.rows: result.add r.id

proc groupIds(vm: ResultCommandsVM): seq[string] =
  for g in vm.groups: result.add g.group.id

suite "/search over every provider":
  test "each group fills in as its provider answers, in the providers' order":
    let f = fixture()
    f.symbols.hold = true
    f.vm.setInput("/s retry")
    check f.vm.kind == qkSearch
    check f.vm.groupIds == @["files", "symbols", "agent-harbor-search"]
    check f.vm.groups[1].group.state == psSearching
    check f.vm.groups[1].rows.len == 0
    check f.vm.groups[0].ids == @["src/upload/retry.py", "tests/test_retry.py"]
    check f.vm.headerText == "Searching\xE2\x80\xA6 2 of 3 providers answered"
    f.symbols.release()
    check f.vm.groups[1].ids == @["retry_once", "retry_with_jitter"]
    check f.vm.headerText == "6 results from 3 providers \xC2\xB7 Enter opens"
    check f.files.asked == @["retry"]
    check f.harbor.queried[0].command == "search"   # Agent Harbor's search as a provider

  test "a superseded query's rows are dropped at once":
    let f = fixture()
    f.vm.setInput("/s retry")
    check f.vm.groups[1].rows.len == 2
    f.symbols.hold = true
    f.vm.setInput("/s retry jitter")
    # The slow provider answered the older text; none of its rows stand.
    # (No file matches the newer text: Files is named on the empty line.)
    check f.vm.groupIds == @["symbols", "agent-harbor-search"]
    check f.vm.emptyProviders == @["Files"]
    check f.vm.groups[0].group.state == psSearching
    check f.vm.groups[0].rows.len == 0
    check f.vm.groups[1].ids == @["ses-1"]
    f.symbols.release()
    check f.vm.groups[0].ids == @["retry_with_jitter"]

  test "an answer to an older query that arrives late changes nothing":
    let f = fixture()
    f.symbols.hold = true
    f.vm.setInput("/s retry")
    f.vm.setInput("/s upload")
    check f.symbols.pendingAnswers == 2
    f.symbols.releaseOne()               # the answer to "retry"
    check f.vm.groups[1].group.state == psSearching
    check f.vm.groups[1].rows.len == 0
    f.symbols.releaseOne()               # the answer to "upload"
    check f.vm.groups[1].ids == @["upload"]

  test "a failing provider says why; the others still answer":
    let f = fixture()
    f.harbor.failures = @[("search", "Agent Harbor is not reachable")]
    f.vm.setInput("/s retry")
    check f.vm.groups[2].group.stateWord == "failed: Agent Harbor is not reachable"
    check f.vm.groups[0].rows.len == 2
    check f.vm.headerText == "4 results from 2 of 3 providers \xC2\xB7 Agent Harbor sessions failed \xC2\xB7 Enter opens"
    # The summary stays neutral; only the failed group says it in the error role.
    check f.vm.headerRole == "caption"

  test "a provider that answered with nothing is named on one line, not drawn as a group":
    let f = fixture()
    f.symbols.answer = proc(text: string): seq[ResultRow] = @[]
    f.vm.setInput("/s retry")
    check f.vm.groupIds == @["files", "agent-harbor-search"]
    check f.vm.emptyProviders == @["Symbols"]
    check f.vm.selectableRows.len == 4     # the empty group holds no row
    # A provider still searching keeps its group; alone, nothing is named.
    f.files.hold = true
    f.vm.setInput("/s upload")
    check f.vm.groupIds == @["files", "agent-harbor-search"]
    check f.vm.groups[0].group.state == psSearching
    f.files.release()
    f.vm.showGroup("files")
    check f.vm.emptyProviders.len == 0

  test "nothing matches: one line in place of the groups":
    let f = fixture()
    f.vm.setInput("/s warp drive")
    check f.vm.groups.len == 0
    check f.vm.notice.text == "Nothing matches \xE2\x80\x9Cwarp drive\xE2\x80\x9D"
    check f.vm.headerText == "Searched 3 providers"

  test "+N more, a group alone and back":
    let f = fixture()
    f.files.answer = proc(text: string): seq[ResultRow] =
      for i in 1 .. 11:
        result.add ResultRow(id: "f" & $i, kind: rkFile, title: "src/retry_" & $i & ".py")
    f.vm.setInput("/s retry")
    check f.vm.groups[0].rows.len == GroupRowLimit
    check f.vm.groups[0].more == 3
    check f.vm.groups[1].first == GroupRowLimit   # selection runs on through the next group
    f.vm.showGroup("files")
    check f.vm.groupIds == @["files"]
    check f.vm.groups[0].rows.len == 11
    check f.vm.groups[0].more == 0
    check f.vm.headerText == "Files \xC2\xB7 11 results \xC2\xB7 Enter opens"
    f.vm.showAll()
    check f.vm.groupIds.len == 3
    f.vm.showGroup("nothing-by-this-id")
    check f.vm.groupIds.len == 3

  test "the selection moves through every row drawn, wrapping":
    let f = fixture()
    f.vm.setInput("/s retry")
    let n = f.vm.selectableRows.len
    check n == 6
    f.vm.moveSelection(-1)
    check f.vm.selected.val == n - 1
    f.vm.moveSelection(1)
    check f.vm.selected.val == 0
    f.vm.moveSelection(3)
    check f.vm.selectedRow.id == "retry_with_jitter"
    check f.vm.isSelected(f.vm.groups[1], 1)
    f.vm.setInput("/s upload")
    check f.vm.selected.val == 0

suite "Agent Harbor's commands":
  test "/ah lists every command with its source":
    let f = fixture()
    f.vm.setInput("/ah")
    check f.vm.kind == qkAhList
    check f.vm.groups[0].ids == @["search", "search-chats", "runbooks"]
    let rows = f.vm.groups[0].rows
    check rows[0].title == "/ah-search"
    check f.vm.aliasesOf(rows[0]) == "/ahs"
    check f.vm.rowTag(rows[0]) == "Agent Harbor"
    check f.vm.rowTag(rows[2]) == "Runbook index"
    check f.vm.headerText == "Agent Harbor commands \xC2\xB7 Enter chooses one"
    f.vm.setInput("/ah-sea")
    check f.vm.groups[0].ids == @["search", "search-chats"]

  test "choosing a command puts its name into the field":
    let f = fixture()
    f.vm.setInput("/ah")
    f.vm.open(2)
    check f.vm.input == "/ah-runbooks "
    check f.vm.kind == qkAhRun
    check f.opened.len == 0

  test "by name and by alias, the same command":
    let f = fixture()
    f.vm.setInput("/ah-search jitter")
    check f.vm.kind == qkAhRun
    check f.vm.groups[0].ids == @["ses-1"]
    check f.vm.headerText == "/ah-search \xC2\xB7 Search sessions \xC2\xB7 Agent Harbor"
    f.vm.setInput("/ahs jitter")
    check f.vm.groups[0].ids == @["ses-1"]
    check f.vm.headerText == "/ahs is /ah-search \xC2\xB7 Search sessions \xC2\xB7 Agent Harbor"
    check f.harbor.queried[^1].command == "search"
    check f.harbor.queried[^1].text == "jitter"

  test "an unknown name says so, with where the list is":
    let f = fixture()
    f.vm.setInput("/ah-sessions retry")
    check f.vm.kind == qkAhUnknown
    check f.vm.groups.len == 0
    check f.vm.notice.text == "No Agent Harbor command named /ah-sessions"
    check f.vm.notice.hint == "/ah lists them"
    check f.vm.notice.term == "/ah-sessions"

  test "Agent Harbor unreachable: the error in place of the rows":
    let f = fixture(unreachable = "GET /api/v1/input-commands failed: connection refused")
    f.vm.setInput("/ah")
    check f.vm.discoveryState == dsFailed
    check f.vm.groups.len == 0
    check f.vm.notice.role == "error"
    check f.vm.notice.text ==
      "Agent Harbor is not reachable: GET /api/v1/input-commands failed: connection refused"
    f.vm.setInput("/ahs retry")
    check f.vm.notice.role == "error"

  test "an extension's command is listed, run, and gone once disabled":
    let f = fixture()
    f.vm.setInput("/ahrb retry")
    check f.vm.kind == qkAhRun
    check f.vm.groups[0].ids == @["rb-1"]
    check f.vm.rowTag(f.vm.groups[0].rows[0]) == "Runbook index"
    f.harbor.disableExtension("runbook-index")
    f.vm.refreshCommands()
    check f.vm.kind == qkAhUnknown          # the open query is read again
    f.vm.setInput("/ah")
    check f.vm.groups[0].ids == @["search", "search-chats"]

  test "the discovery's answer after disposal changes nothing":
    let f = fixture()
    f.vm.setInput("/ah")
    let before = f.vm.revision.val
    f.vm.dispose()
    f.harbor.unreachable = "gone"
    f.vm.refreshCommands()
    check f.vm.revision.val == before

  test "a search's rows after the owner is disposed change nothing":
    # Disposed with the root it was made under, never by `vm.dispose()`:
    # the held provider's rows are ignored because the ViewModel base marks
    # the sheet disposed when that root goes.
    var f: ref Fixture
    var before: int
    createRoot proc(disposeRoot: proc()) =
      f = fixture()
      f.symbols.hold = true
      f.vm.setInput("/s retry")
      before = f.vm.revision.val
      disposeRoot()
    check f.vm.isDisposed
    f.symbols.release()
    check f.vm.revision.val == before
    check f.vm.groups[1].group.state == psSearching
    check f.vm.groups[1].rows.len == 0

suite "rich rows":
  test "a box where HTML is on, its text form where it is off":
    let f = fixture()
    f.vm.setInput("/ahs jitter")
    let r = f.vm.groups[0].rows[0]
    check f.vm.showsHtml(r)
    check not f.vm.scriptsBlocked(r)          # a built-in command: trusted
    check htmlHeightOf(r) == DefaultHtmlHeight
    check htmlHeightOf(ResultRow(htmlHeight: 600)) == MaxHtmlHeight
    f.vm.setHtmlEnabled(false)
    check not f.vm.showsHtml(r)
    check f.vm.headerText.endsWith("Rich\xC2\xA0results\xC2\xA0shown\xC2\xA0as\xC2\xA0text")
    # Only where a row has a rich form: a query whose rows have none says
    # nothing about it.
    f.vm.setInput("/s client")
    check f.vm.groups[0].rows.len == 1
    check "Rich" notin f.vm.headerText

  test "an untrusted box's script is not run, and that is said":
    let f = fixture()
    f.vm.setInput("/ahrb retry")
    let r = f.vm.groups[0].rows[0]
    check f.vm.showsHtml(r)
    check f.vm.scriptsBlocked(r)

suite "opening a row":
  test "each kind opens where it says, and the header says what was opened":
    let f = fixture()
    f.vm.setInput("/s retry")
    f.vm.openSelected()
    check f.opened == @[("src/upload/retry.py", otEditor)]
    check f.vm.headerText == "Opened src/upload/retry.py"
    check f.vm.headerRole == "body"
    f.vm.setInput("/s jitter")
    let session = f.vm.selectableRows.len - 1
    f.vm.open(session)
    check f.opened[^1] == ("ses-1", otSessionTab)
    check f.vm.headerText == "Opened Retry uploads with jitter as a tab"

  test "a URL CodeTracer cannot open goes to the system, and the row says so":
    let f = fixture()
    f.vm.setInput("/ahrb retry")
    let r = f.vm.groups[0].rows[0]
    check not f.vm.openedOutside(r)
    f.vm.open(0)
    check f.opened == @[("rb-1", otOutside)]
    check f.vm.openedOutside(r)
    check f.vm.headerText == "Opened outside CodeTracer: https://runbooks.example.invalid/retrying-uploads"
    f.vm.setInput("/ahrb retry ")
    check not f.vm.openedOutside(r)            # a new query forgets it

suite "completions in an instruction":
  test "@ lists agents, repositories and files; Tab inserts one":
    let f = fixture()
    f.vm.setInput("/ai Run the retry test with @")
    check f.vm.kind == qkCompletion
    check f.vm.groupIds == @["agents", "repositories", "files"]
    check f.vm.headerText == "Completing @ \xC2\xB7 Tab inserts it"
    f.vm.setInput("/ai Run the retry test with @co")
    check f.vm.groupIds == @["agents"]
    check f.vm.groups[0].ids == @["agent:Codex", "agent:Opencode"]
    check f.vm.insertSelected()
    check f.vm.input == "/ai Run the retry test with @Codex "
    check f.vm.kind == qkNone

  test "/ lists workflows and chat capabilities":
    let f = fixture()
    f.vm.setInput("/ai Check the backoff and /")
    check f.vm.groupIds == @["workflows", "capabilities"]
    f.vm.setInput("/ai Check the backoff and /th")
    check f.vm.groups[0].ids == @["capability:think"]
    f.vm.setInput("/ai Check the backoff and /zz")
    check f.vm.groups.len == 0
    check f.vm.notice.text == "Nothing completes /zz"

suite "the launcher's abilities (OMNI-AREQ5)":
  test "each ability's route reaches something the omnibox shows":
    let f = fixture()
    var unreached: seq[string]
    for a in LauncherAbilities:
      f.vm.setInput(a.route)
      let shows = f.vm.kind != qkAhUnknown and
                  (f.vm.kind != qkNone or a.route.startsWith(AgentPrefix))
      if not shows: unreached.add a.ability
    check unreached.len == 0
    check unroutedAbilities(LauncherAbilities, f.vm.commandList).len == 0

  test "an ability whose route is gone is reported by name":
    let f = fixture(unreachable = "connection refused")
    let missing = unroutedAbilities(LauncherAbilities, f.vm.commandList)
    check missing == @["run an input command by its name", "run an input command by its alias"]

suite "the discovery with answers still out":
  # The discovery asks one question (the surface's commands), asked again
  # by `refreshCommands`, which replaces the call still out at once, so
  # there is no question that moves away and back. The queries keep
  # nim-agents' `ResultSearch` generation: an older query's late rows and
  # rows after the disposal are covered in the suites above.

  test "a refresh shows its wait to a reader that tracks the sheet":
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      check vm.discoveryState == dsLoading
      harbor.answerDiscovery(0)
      vm.setInput("/ah")
      let state = createMemo(proc(): DiscoveryState = vm.discoveryState)
      let header = createMemo(proc(): string = vm.headerText)
      check state.val == dsReady
      check header.val == "Agent Harbor commands \xC2\xB7 Enter chooses one"
      vm.refreshCommands()
      check state.val == dsLoading
      check header.val == "Asking Agent Harbor for its commands\xE2\x80\xA6"
      check vm.commandList.len == 3      # the commands listed before, kept
      harbor.answerDiscovery(1)
      check state.val == dsReady
      check header.val == "Agent Harbor commands \xC2\xB7 Enter chooses one"
      vm.dispose()
      disposeRoot()

  test "a refresh's answer replaces an older one still out, inside a batch too":
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      vm.setInput("/ah")
      vm.refreshCommands()
      check harbor.discoveries.len == 2
      let before = vm.revision.val
      harbor.answerDiscovery(0)          # the first discovery's late answer
      check vm.discoveryState == dsLoading
      check vm.revision.val == before
      batch proc() =
        vm.refreshCommands()
        harbor.answerDiscovery(1)        # replaced in this batch
      check harbor.discoveries.len == 3
      check vm.discoveryState == dsLoading
      check vm.revision.val == before
      harbor.disableExtension("runbook-index")
      harbor.answerDiscovery(2)
      check vm.discoveryState == dsReady
      check vm.groups[0].ids == @["search", "search-chats"]
      vm.dispose()
      disposeRoot()

  test "a refresh inside a batch, with a source that answers while it is called":
    let f = fixture()
    f.vm.setInput("/ahrb retry")
    check f.vm.kind == qkAhRun
    batch proc() =
      f.harbor.disableExtension("runbook-index")
      f.vm.refreshCommands()
    check f.vm.discoveryState == dsReady
    check f.vm.kind == qkAhUnknown       # the open query is read again
    check f.vm.commandList.len == 2

  test "a failed refresh, then the older answer, writes nothing":
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      vm.setInput("/ah")
      vm.refreshCommands()
      harbor.failDiscovery(1, "GET /api/v1/input-commands failed: connection refused")
      check vm.discoveryState == dsFailed
      check vm.notice.text ==
        "Agent Harbor is not reachable: GET /api/v1/input-commands failed: connection refused"
      harbor.answerDiscovery(0)
      check vm.discoveryState == dsFailed
      check vm.commandList.len == 0
      check vm.groups.len == 0
      # Asked again, it recovers.
      vm.refreshCommands()
      harbor.answerDiscovery(2)
      check vm.discoveryState == dsReady
      check vm.commandList.len == 3
      vm.dispose()
      disposeRoot()

  test "a discovery answered after the sheet was disposed writes nothing":
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      vm.setInput("/ah")
      let before = vm.revision.val
      vm.dispose()
      harbor.answerDiscovery(0)
      check vm.revision.val == before
      check vm.commandList.len == 0
      disposeRoot()

suite "readiness marks":
  test "the discovery's and a query's readiness marks, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var marks: seq[int64]
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      clock.advance(7)
      marks.add vm.readiness.completeAt("agent-harbor-commands")   # -1
      harbor.answerDiscovery(0)
      marks.add vm.readiness.completeAt("agent-harbor-commands")   # 7
      # A refresh starts them again; a failed one marks nothing, and the
      # replaced answer neither.
      vm.refreshCommands()
      vm.refreshCommands()
      harbor.answerDiscovery(1)
      marks.add vm.readiness.completeAt("agent-harbor-commands")   # -1
      harbor.failDiscovery(2, "connection refused")
      marks.add vm.readiness.completeAt("agent-harbor-commands")   # -1
      vm.refreshCommands()
      clock.advance(3)
      harbor.answerDiscovery(3)
      marks.add vm.readiness.completeAt("agent-harbor-commands")   # 3
      vm.dispose()
      disposeRoot()
    # A query's groups: the first shown at once (Files and Agent Harbor's
    # search answer while they are called), all once the held one answers.
    let f = fixture()
    f.symbols.hold = true
    f.vm.setInput("/s retry")
    marks.add f.vm.queryReadiness.firstAt("results")               # 0
    marks.add f.vm.queryReadiness.completeAt("results")            # -1
    clock.advance(4)
    f.symbols.release()
    marks.add f.vm.queryReadiness.completeAt("results")            # 4
    # A new query starts them again; the older query's answer marks nothing.
    f.vm.setInput("/s upload")
    f.vm.setInput("/s retry jitter")
    f.symbols.releaseOne()                                         # "upload"'s
    marks.add f.vm.queryReadiness.completeAt("results")            # -1
    clock.advance(2)
    f.symbols.releaseOne()
    marks.add f.vm.queryReadiness.completeAt("results")            # 2
    check marks == @[-1'i64, 7, -1, -1, 3, 0, -1, 4, -1, 2]

suite "the commands listed, over every order of answers, failures and refreshes":
  # The commands listed are those of the discovery's last answer, kept
  # while it is asked again, and none from a failure until the next answer:
  # the async value keeps its last answer through a failure, and a refresh
  # after one reads `pending` as one after an answer does, so a sheet that
  # listed the value's answer would bring back the commands the failure
  # withdrew while the refresh is out.

  test "a refresh after a failed discovery lists no commands until it answers":
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      harbor.answerDiscovery(0)
      check vm.commandList.len == 3
      vm.refreshCommands()
      harbor.failDiscovery(1, "connection refused")
      check vm.discoveryState == dsFailed
      check vm.commandList.len == 0
      vm.refreshCommands()
      check vm.discoveryState == dsLoading
      check vm.commandList.len == 0      # the failure listed none
      vm.setInput("/ahrb retry")
      check vm.kind != qkAhRun           # no command is known to run
      harbor.answerDiscovery(2)
      check vm.discoveryState == dsReady
      check vm.commandList.len == 3
      vm.dispose()
      disposeRoot()

  test "a refresh after the sheet was disposed asks nothing":
    # Before the port a refresh after the disposal still called the source
    # (its answer was then dropped); now it does nothing.
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      vm.dispose()
      vm.refreshCommands()
      check harbor.discoveries.len == 1
      disposeRoot()

  type Seen = tuple[commands: int, state: DiscoveryState, typed: QueryKind]

  proc play(steps: string): Seen =
    ## Plays `steps` on a fresh sheet whose discovery answers are held:
    ## `a` the newest discovery answers, `f` it fails, `o` the one asked
    ## before it answers late, `p` that one fails late, `m` the newest
    ## answers that the source does not know the surface (`missing`), `r`
    ## `refreshCommands`, `x` the extension is disabled (later answers list
    ## 2 commands), `d` the sheet is disposed, `[..]` those steps inside one
    ## batch. Then reads the commands listed, the discovery's state and what
    ## `/ahrb retry` typed now asks for.
    var seen: Seen
    createRoot proc(disposeRoot: proc()) =
      let (vm, harbor) = heldFixture()
      proc step(c: char) =
        case c
        of 'a': harbor.answerDiscovery(harbor.discoveries.high)
        of 'f': harbor.failDiscovery(harbor.discoveries.high, "connection refused")
        of 'o': harbor.answerDiscovery(harbor.discoveries.high - 1)
        of 'p': harbor.failDiscovery(harbor.discoveries.high - 1, "connection reset")
        of 'r': vm.refreshCommands()
        of 'x': harbor.disableExtension("runbook-index")
        of 'm': harbor.discoveries[^1][1](missingResult[seq[InputCommand]]("no such surface"))
        of 'd': vm.dispose()
        else: doAssert false, "unknown step " & c
      var i = 0
      while i < steps.len:
        if steps[i] == '[':
          let close = steps.find(']', i)
          let inner = steps[i + 1 ..< close]
          batch proc() =
            for c in inner: step(c)
          i = close + 1
        else:
          step(steps[i])
          inc i
      seen.commands = vm.commandList.len
      seen.state = vm.discoveryState
      vm.setInput("/ahrb retry")
      seen.typed = vm.kind
      vm.dispose()
      disposeRoot()
    seen

  # Each row written out by hand; every row also holds for the sheet
  # before the discovery was an async value (its own counter and phase).
  const Orders: seq[(string, Seen)] = @[
    ("", (0, dsLoading, qkAhUnknown)),       # the first discovery out
    ("a", (3, dsReady, qkAhRun)),
    ("f", (0, dsFailed, qkAhUnknown)),
    ("r", (0, dsLoading, qkAhUnknown)),      # refreshed before any answer
    ("ra", (3, dsReady, qkAhRun)),
    ("ro", (0, dsLoading, qkAhUnknown)),     # the replaced first ask's answer
    ("ar", (3, dsLoading, qkAhRun)),         # a refresh keeps the answer
    ("arxa", (2, dsReady, qkAhUnknown)),
    ("arxo", (3, dsLoading, qkAhRun)),       # the replaced ask's late answer
    ("arf", (0, dsFailed, qkAhUnknown)),
    ("fr", (0, dsLoading, qkAhUnknown)),     # a refresh after a failure
    ("fra", (3, dsReady, qkAhRun)),
    ("frf", (0, dsFailed, qkAhUnknown)),
    ("arfr", (0, dsLoading, qkAhUnknown)),   # ... after an answer, then a failure
    ("arfra", (3, dsReady, qkAhRun)),
    ("arfro", (0, dsLoading, qkAhUnknown)),  # the failed ask's late answer
    ("arrxo", (3, dsLoading, qkAhRun)),
    ("a[r]", (3, dsLoading, qkAhRun)),
    ("a[xra]", (2, dsReady, qkAhUnknown)),
    ("a[rf]", (0, dsFailed, qkAhUnknown)),
    ("f[ra]", (3, dsReady, qkAhRun)),
    ("[fr]", (0, dsLoading, qkAhUnknown)),
    ("[ar]", (3, dsLoading, qkAhRun)),
    ("[arf]", (0, dsFailed, qkAhUnknown)),
    ("[arfr]", (0, dsLoading, qkAhUnknown)),
    ("[arfra]", (3, dsReady, qkAhRun)),
    ("ar[xo]", (3, dsLoading, qkAhRun)),
    ("arf[r]", (0, dsLoading, qkAhUnknown)),
    ("m", (0, dsFailed, qkAhUnknown)),       # the source does not know the surface
    ("arm", (0, dsFailed, qkAhUnknown)),
    ("armr", (0, dsLoading, qkAhUnknown)),
    ("ardf", (3, dsLoading, qkAhRun)),       # a failure after the disposal
    ("arfda", (0, dsFailed, qkAhUnknown)),   # an answer after the disposal
    # A replaced ask's late answer or failure inside the batch whose refresh
    # replaced it, and a disposal inside a batch.
    ("ar[rxo]", (3, dsLoading, qkAhRun)),
    ("ar[rxoa]", (2, dsReady, qkAhUnknown)),
    ("ar[rxo]a", (2, dsReady, qkAhUnknown)),
    ("ar[rp]", (3, dsLoading, qkAhRun)),
    ("ar[rp]a", (3, dsReady, qkAhRun)),
    ("arrp", (3, dsLoading, qkAhRun)),
    ("[rxo]", (0, dsLoading, qkAhUnknown)),
    ("[rp]", (0, dsLoading, qkAhUnknown)),
    ("[rpa]", (3, dsReady, qkAhRun)),
    ("rr[or]", (0, dsLoading, qkAhUnknown)),
    ("r[ar]", (3, dsLoading, qkAhRun)),
    ("arf[rxo]", (0, dsLoading, qkAhUnknown)),
    ("arf[rp]a", (3, dsReady, qkAhRun)),
    ("ar[da]", (3, dsLoading, qkAhRun)),
    ("ar[rd]p", (3, dsLoading, qkAhRun)),
    ("[ard]f", (3, dsLoading, qkAhRun)),
  ]

  for (steps, expected) in Orders:
    test "steps '" & steps & "'":
      check play(steps) == expected
