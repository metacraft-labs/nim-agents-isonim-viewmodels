## When `support/session_end` takes a session's history for ended. Pure: the
## pages are written here, newest event first as the server sends them.

import std/[json, unittest]
import ./support/session_end

suite "a session's history has ended":
  test "at its final status, also with the launcher's logs after it":
    check endsFinal(%*[{"type": "status", "status": "failed"}])
    check endsFinal(%*[{"type": "log", "level": "error"},
      {"type": "log", "level": "error"},
      {"type": "status", "status": "failed"},
      {"type": "status", "status": "running"}])

  test "not while the newest status is not final, or there is none":
    check not endsFinal(%*[{"type": "log"},
      {"type": "status", "status": "running"},
      {"type": "status", "status": "failed"}])
    check not endsFinal(%*[{"type": "log"}])
    check not endsFinal(%*[])
    check not endsFinal(nil)
