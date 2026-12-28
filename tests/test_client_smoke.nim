## test_client_smoke - smoke test for the TermAssertClient library.
##
## Spins up an independent native IPC peer in a separate process, exposes its
## path via $TERM_ASSERT_URI, then exercises connectHarness / ping /
## requestScreenshot / requestExit and verifies the wire protocol.
##
## The responder deliberately stubs TermAssert to provide an independent wire
## oracle without a circular dependency. Socket operations, process isolation,
## JSON parsing and the production client are real integration boundaries.

import std/[unittest, json, os]
import term_assert_client

when defined(windows):
  import std/[osproc, streams, monotimes, times, winlean, widestrs]
  {.compile: "windows_ipc_deadline.c".}
  proc startOperationDeadline(): pointer {.importc: "tac_start_operation_deadline".}
  proc finishOperationDeadline(p: pointer): cint {.importc: "tac_finish_operation_deadline".}
  proc startFixtureDeadline(): Handle {.importc: "tac_start_fixture_deadline".}
  proc finishFixtureDeadline(timer: Handle): cint {.importc: "tac_finish_fixture_deadline".}
  proc connectNamedPipe(handle: Handle; overlapped: pointer): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "ConnectNamedPipe".}
  proc waitNamedPipe(path: WideCString; timeout: DWORD): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "WaitNamedPipeW".}

  template boundedOperation(body: untyped) =
    block:
      let deadline = startOperationDeadline()
      doAssert deadline != nil, "cannot create five-second operation deadline"
      try:
        body
      finally:
        doAssert finishOperationDeadline(deadline) == 0,
          "named-pipe operation timeout or deadline lifecycle failure"

  proc betweenCallsTimeout(path: WideCString): cint {.importc: "tac_between_calls_timeout".}

  proc serveWindowsProtocol(path: string; stall: bool = false) =
    let deadline = startFixtureDeadline()
    doAssert deadline != Handle(0), "cannot create ten-second fixture deadline"
    defer: doAssert finishFixtureDeadline(deadline) == 0
    let widePath = newWideCString(path)
    let pipe = createNamedPipe(widePath, PIPE_ACCESS_DUPLEX, 0, 1, 4096, 4096, 5000, nil)
    doAssert pipe != INVALID_HANDLE_VALUE
    defer: discard closeHandle(pipe)
    let connected = connectNamedPipe(pipe, nil)
    doAssert connected != 0 or int(osLastError()) == 535 # ERROR_PIPE_CONNECTED
    for expected in [%*{"cmd": "ping"},
                     %*{"cmd": "screenshot", "label": "first"},
                     %*{"cmd": "exit", "code": 0}]:
      var line = ""
      while true:
        var ch: char
        var count: int32
        doAssert readFile(pipe, addr ch, 1, addr count, nil) != 0
        doAssert count == 1
        if ch == '\n': break
        doAssert line.len < 65536
        line.add ch
      let parsed = parseJson(line)
      doAssert parsed.kind == JObject
      doAssert parsed.hasKey("cmd")
      doAssert parsed == expected
      if stall: winlean.sleep(10000) # Real stalled peer; fixture timer still owns 10s bound.
      var response = %*{"ok": true}
      if expected["cmd"].getStr == "ping": response["pong"] = %true
      let bytes = $response & "\n"
      var offset = 0
      while offset < bytes.len:
        var count: int32
        doAssert writeFile(pipe, unsafeAddr bytes[offset], int32(bytes.len - offset),
                           addr count, nil) != 0
        doAssert count > 0
        offset += int(count)

  if paramCount() in [2, 3] and paramStr(1) == "--tac-pipe-server":
    try:
      serveWindowsProtocol(paramStr(2), paramCount() == 3 and paramStr(3) == "stall")
      quit(0)
    except Exception:
      quit(1)

  suite "TermAssertClient smoke":
    test "connect + ping + screenshot + exit":
      let path = "\\\\.\\pipe\\TermAssert-test-" & $getCurrentProcessId()
      let hadUri = existsEnv("TERM_ASSERT_URI")
      let originalUri = getEnv("TERM_ASSERT_URI")
      defer:
        if hadUri: putEnv("TERM_ASSERT_URI", originalUri)
        else: delEnv("TERM_ASSERT_URI")
      putEnv("TERM_ASSERT_URI", path)
      let started = getMonoTime()
      let child = startProcess(getAppFilename(), args = @["--tac-pipe-server", path],
                               options = {})
      var terminal = false
      defer:
        if not terminal:
          if peekExitCode(child) < 0: terminate(child)
          let code = waitForExit(child, 5000)
          doAssert code >= 0, "owned fixture did not terminate"
        close(child)
      let widePath = newWideCString(path)
      while waitNamedPipe(widePath, 10) == 0:
        doAssert peekExitCode(child) < 0, "fixture failed before pipe readiness"
        doAssert (getMonoTime() - started).inMilliseconds < 5000,
          "fixture pipe readiness timeout"
        os.sleep(10)
      var client = connectHarness()
      defer: client.close()
      boundedOperation:
        check client.ping()
      boundedOperation:
        client.requestScreenshot("first")
      boundedOperation:
        client.requestExit(0)
      check client.isConnected
      let remaining = max(1, 10000 - int((getMonoTime() - started).inMilliseconds))
      let code = waitForExit(child, remaining)
      terminal = code >= 0
      check terminal
      check code == 0
    test "missing named pipe refuses connection":
      let path = "\\\\.\\pipe\\TermAssert-missing-" & $getCurrentProcessId()
      expect TuiTestClientError:
        var client = connectHarness(path)
        client.close()

    proc expectWindowsNotConnected(client: var TuiTestClient) =
      boundedOperation:
        var raisedPing = false
        try:
          discard client.ping()
        except TuiTestClientError as e:
          raisedPing = true
          check e.msg == "client is not connected"
        check raisedPing
      boundedOperation:
        var raisedShot = false
        try:
          client.requestScreenshot("none")
        except TuiTestClientError as e:
          raisedShot = true
          check e.msg == "client is not connected"
        check raisedShot
      boundedOperation:
        var raisedExit = false
        try:
          client.requestExit(1)
        except TuiTestClientError as e:
          raisedExit = true
          check e.msg == "client is not connected"
        check raisedExit

    test "TuiTestClient() is not connected":
      var client = TuiTestClient()
      check not client.isConnected
      expectWindowsNotConnected(client)
      client.close()
      check not client.isConnected
      client.close()
      check not client.isConnected
      expectWindowsNotConnected(client)

    test "var c: TuiTestClient is not connected":
      var client: TuiTestClient
      check not client.isConnected
      expectWindowsNotConnected(client)
      client.close()
      check not client.isConnected

    test "default(TuiTestClient) is not connected":
      var client = default(TuiTestClient)
      check not client.isConnected
      expectWindowsNotConnected(client)
      client.close()
      check not client.isConnected

    test "newSeq[TuiTestClient](1) is not connected":
      var clients = newSeq[TuiTestClient](1)
      check not clients[0].isConnected
      expectWindowsNotConnected(clients[0])
      clients[0].close()
      check not clients[0].isConnected

    test "failed connect leaves no connected client":
      let path = "\\\\.\\pipe\\TermAssert-missing-owned-" & $getCurrentProcessId()
      expect TuiTestClientError:
        discard connectHarness(path)

    test "moved-from client is not connected":
      let path = "\\\\.\\pipe\\TermAssert-move-" & $getCurrentProcessId()
      let started = getMonoTime()
      let child = startProcess(getAppFilename(), args = @["--tac-pipe-server", path],
                               options = {})
      var terminal = false
      defer:
        if not terminal:
          if peekExitCode(child) < 0: terminate(child)
          let code = waitForExit(child, 5000)
          doAssert code >= 0, "owned fixture did not terminate"
        close(child)
      let widePath = newWideCString(path)
      while waitNamedPipe(widePath, 10) == 0:
        doAssert peekExitCode(child) < 0, "fixture failed before pipe readiness"
        doAssert (getMonoTime() - started).inMilliseconds < 5000,
          "fixture pipe readiness timeout"
        os.sleep(10)
      var src = connectHarness(path)
      var dst = move(src)
      check dst.isConnected
      check not src.isConnected
      expectWindowsNotConnected(src)
      src.close()
      src.close()
      boundedOperation:
        check dst.ping()
      boundedOperation:
        dst.requestScreenshot("first")
      boundedOperation:
        dst.requestExit(0)
      dst.close()
      let remaining = max(1, 10000 - int((getMonoTime() - started).inMilliseconds))
      let code = waitForExit(child, remaining)
      terminal = code >= 0
      check terminal
      check code == 0

    test "closed client stays disconnected after double close":
      let path = "\\\\.\\pipe\\TermAssert-close-" & $getCurrentProcessId()
      let started = getMonoTime()
      let child = startProcess(getAppFilename(), args = @["--tac-pipe-server", path],
                               options = {})
      var terminal = false
      defer:
        if not terminal:
          if peekExitCode(child) < 0: terminate(child)
          let code = waitForExit(child, 5000)
          doAssert code >= 0, "owned fixture did not terminate"
        close(child)
      let widePath = newWideCString(path)
      while waitNamedPipe(widePath, 10) == 0:
        doAssert peekExitCode(child) < 0, "fixture failed before pipe readiness"
        doAssert (getMonoTime() - started).inMilliseconds < 5000,
          "fixture pipe readiness timeout"
        os.sleep(10)
      var client = connectHarness(path)
      check client.isConnected
      boundedOperation:
        check client.ping()
      boundedOperation:
        client.requestScreenshot("first")
      boundedOperation:
        client.requestExit(0)
      client.close()
      check not client.isConnected
      client.close()
      check not client.isConnected
      boundedOperation:
        var raised = false
        try:
          discard client.ping()
        except TuiTestClientError as e:
          raised = true
          check e.msg == "client is not connected"
        check raised
      let remaining = max(1, 10000 - int((getMonoTime() - started).inMilliseconds))
      let code = waitForExit(child, remaining)
      terminal = code >= 0
      check terminal
      check code == 0

    test "deadline cancels read started after its first cancellation":
      let path = "\\\\.\\pipe\\TermAssert-gap-" & $getCurrentProcessId()
      let started = getMonoTime()
      let child = startProcess(getAppFilename(),
        args = @["--tac-pipe-server", path, "stall"], options = {})
      defer:
        try:
          if peekExitCode(child) < 0: terminate(child)
          doAssert waitForExit(child, 5000) >= 0, "owned stalled peer did not terminate"
        finally:
          close(child)
      let widePath = newWideCString(path)
      while waitNamedPipe(widePath, 10) == 0:
        doAssert peekExitCode(child) < 0
        doAssert (getMonoTime() - started).inMilliseconds < 5000
        os.sleep(10)
      check betweenCallsTimeout(widePath) == 0

    test "fixture deadline fails a real unconnected child":
      let path = "\\\\.\\pipe\\TermAssert-unconnected-" & $getCurrentProcessId()
      let child = startProcess(getAppFilename(), args = @["--tac-pipe-server", path],
                               options = {})
      var terminal = false
      defer:
        try:
          if not terminal:
            if peekExitCode(child) < 0: terminate(child)
            doAssert waitForExit(child, 5000) >= 0
        finally:
          close(child)
      let code = waitForExit(child, 11000)
      terminal = code >= 0
      check terminal
      check code == 125 # Timeout is expected failure, never protocol success.

else:
  import std/[posix, osproc]

  proc allocPath(): string =
    var dir = getEnv("TMPDIR")
    if dir.len == 0: dir = "/tmp"
    dir / ("term_assert_client_test_" & $getCurrentProcessId() & ".sock")

  proc startServer(path: string): cint =
    discard unlink(cstring(path))
    let sh = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    doAssert sh.cint != -1
    var addrUn: Sockaddr_un
    addrUn.sun_family = typeof(addrUn.sun_family)(AF_UNIX)
    copyMem(addr addrUn.sun_path[0], cstring(path), path.len)
    addrUn.sun_path[path.len] = '\0'
    doAssert bindSocket(sh, cast[ptr SockAddr](addr addrUn),
                        SockLen(sizeof(addrUn))) == 0
    doAssert listen(sh, 1) == 0
    return sh.cint

  proc serveProtocol(lfd: cint) =
    discard alarm(10)
    let sh = posix.accept(SocketHandle(lfd), nil, nil)
    doAssert sh.cint != -1
    discard posix.close(lfd)
    let cfd = sh.cint
    defer: discard posix.close(cfd)
    for expected in [%*{"cmd": "ping"},
                     %*{"cmd": "screenshot", "label": "first"},
                     %*{"cmd": "exit", "code": 0}]:
      var line = ""
      while true:
        var ch: char
        let n = posix.read(cfd, addr ch, 1)
        doAssert n == 1
        if ch == '\n': break
        line.add ch
      let parsed = parseJson(line)
      doAssert parsed.kind == JObject
      doAssert parsed.hasKey("cmd")
      doAssert parsed == expected
      var resp = %*{"ok": true}
      if expected["cmd"].getStr == "ping": resp["pong"] = %true
      let data = $resp & "\n"
      var offset = 0
      while offset < data.len:
        let n = posix.write(cfd, unsafeAddr data[offset], data.len - offset)
        doAssert n > 0
        offset += n

  proc reap(pid: Pid; status: var cint): Pid =
    while true:
      result = waitpid(pid, status, 0)
      if result != -1 or errno != EINTR: return

  proc servePing(lfd: cint) =
    discard alarm(10)
    let sh = posix.accept(SocketHandle(lfd), nil, nil)
    doAssert sh.cint != -1
    let cfd = sh.cint
    defer: discard posix.close(cfd)
    var line = ""
    while true:
      var ch: char
      let n = posix.read(cfd, addr ch, 1)
      doAssert n == 1
      if ch == '\n': break
      line.add ch
    let parsed = parseJson(line)
    doAssert parsed == %*{"cmd": "ping"}
    let data = $(%*{"ok": true, "pong": true}) & "\n"
    var offset = 0
    while offset < data.len:
      let n = posix.write(cfd, unsafeAddr data[offset], data.len - offset)
      doAssert n > 0
      offset += n

  proc serveUntilEof(lfd: cint; readyFd: cint) =
    ## Accept one client, arm its read timeout, tell the parent, then require EOF.
    discard alarm(10)
    let sh = posix.accept(SocketHandle(lfd), nil, nil)
    doAssert sh.cint != -1
    discard posix.close(lfd)
    let cfd = sh.cint
    defer: discard posix.close(cfd)
    var timeout = Timeval(tv_sec: Time(5), tv_usec: Suseconds(0))
    doAssert setsockopt(SocketHandle(cfd), SOL_SOCKET, SO_RCVTIMEO,
                       addr timeout, SockLen(sizeof(timeout))) == 0
    var ready: char = 'R'
    doAssert posix.write(readyFd, addr ready, 1) == 1
    discard posix.close(readyFd)
    var ch: char
    while true:
      let n = posix.read(cfd, addr ch, 1)
      if n < 0:
        if errno == EINTR: continue
        # Timed out or failed: the connection was still open.
        exitnow(1)
      if n == 0:
        return
      # Unexpected payload: the peer wrote instead of closing.
      exitnow(2)

  proc readReady(fd: cint) =
    var ready: char
    while true:
      let n = posix.read(fd, addr ready, 1)
      if n < 0 and errno == EINTR: continue
      doAssert n == 1 and ready == 'R'
      return

  proc stopOwnedHelper(helper: Process) =
    if peekExitCode(helper) < 0:
      terminate(helper)
    doAssert waitForExit(helper, 5000) >= 0, "owned exec helper did not terminate"

  proc stdioStillOpen(): bool =
    fcntl(0, F_GETFD) != -1 and fcntl(1, F_GETFD) != -1 and fcntl(2, F_GETFD) != -1

  proc expectNotConnectedRequest(client: var TuiTestClient) =
    var raisedPing = false
    try:
      discard client.ping()
    except TuiTestClientError as e:
      raisedPing = true
      check e.msg == "client is not connected"
    check raisedPing
    var raisedShot = false
    try:
      client.requestScreenshot("none")
    except TuiTestClientError as e:
      raisedShot = true
      check e.msg == "client is not connected"
    check raisedShot
    var raisedExit = false
    try:
      client.requestExit(1)
    except TuiTestClientError as e:
      raisedExit = true
      check e.msg == "client is not connected"
    check raisedExit

  proc boundClient(client: var TuiTestClient) =
    var timeout = Timeval(tv_sec: Time(5), tv_usec: Suseconds(0))
    doAssert setsockopt(SocketHandle(client.fd), SOL_SOCKET, SO_RCVTIMEO,
                       addr timeout, SockLen(sizeof(timeout))) == 0
    doAssert setsockopt(SocketHandle(client.fd), SOL_SOCKET, SO_SNDTIMEO,
                       addr timeout, SockLen(sizeof(timeout))) == 0

  proc checkUnconnected(client: var TuiTestClient) =
    doAssert not client.isConnected
    check not client.isConnected
    expectNotConnectedRequest(client)
    check stdioStillOpen()
    client.close()
    check not client.isConnected
    check stdioStillOpen()
    client.close()
    check not client.isConnected
    check stdioStillOpen()
    expectNotConnectedRequest(client)
    check stdioStillOpen()

  suite "TermAssertClient smoke":
    test "connect + ping + screenshot + exit":
      let path = allocPath()
      let lfd = startServer(path)
      defer:
        discard posix.close(lfd)
        discard unlink(cstring(path))
      let hadUri = existsEnv("TERM_ASSERT_URI")
      let originalUri = getEnv("TERM_ASSERT_URI")
      defer:
        if hadUri: putEnv("TERM_ASSERT_URI", originalUri)
        else: delEnv("TERM_ASSERT_URI")
      putEnv("TERM_ASSERT_URI", path)

      # Fork before constructing the client or starting any test worker threads.
      let child = fork()
      doAssert child >= 0
      if child == 0:
        try:
          serveProtocol(lfd)
          exitnow(0)
        except Exception:
          exitnow(1)
      var reaped = false
      defer:
        if not reaped:
          discard kill(child, SIGKILL)
          var status: cint
          discard reap(child, status)

      var client = connectHarness()
      defer: client.close()
      # Bound real transport operations without adding a production timeout API.
      var timeout = Timeval(tv_sec: Time(5), tv_usec: Suseconds(0))
      doAssert setsockopt(SocketHandle(client.fd), SOL_SOCKET, SO_RCVTIMEO,
                         addr timeout, SockLen(sizeof(timeout))) == 0
      doAssert setsockopt(SocketHandle(client.fd), SOL_SOCKET, SO_SNDTIMEO,
                         addr timeout, SockLen(sizeof(timeout))) == 0
      let pong = client.ping()
      check pong
      client.requestScreenshot("first")
      client.requestExit(0)
      check client.isConnected
      var status: cint
      let waited = reap(child, status)
      reaped = waited == child
      check waited == child
      check WIFEXITED(status)
      check WEXITSTATUS(status) == 0

    test "TuiTestClient() is not connected":
      # A request on a never-connected client used to write to and read from
      # fd 0 and could block forever, so the case runs under a five-second alarm.
      discard alarm(5)
      defer: discard alarm(0)
      var client = TuiTestClient()
      checkUnconnected(client)

    test "var c: TuiTestClient is not connected":
      discard alarm(5)
      defer: discard alarm(0)
      var client: TuiTestClient
      checkUnconnected(client)

    test "failed connect does not close standard descriptors":
      discard alarm(5)
      defer: discard alarm(0)
      var raised = false
      try:
        discard connectHarness("/nonexistent/term-assert-client.sock")
      except TuiTestClientError:
        raised = true
      check raised
      check stdioStillOpen()

    test "moved-from client is not connected":
      discard alarm(10)
      defer: discard alarm(0)
      let path = allocPath()
      let lfd = startServer(path)
      defer:
        discard posix.close(lfd)
        discard unlink(cstring(path))
      let child = fork()
      doAssert child >= 0
      if child == 0:
        try:
          serveProtocol(lfd)
          exitnow(0)
        except Exception:
          exitnow(1)
      var reaped = false
      defer:
        if not reaped:
          discard kill(child, SIGKILL)
          var status: cint
          discard reap(child, status)
      var src = connectHarness(path)
      var dst = move(src)
      defer: dst.close()
      boundClient(dst)
      check dst.isConnected
      check not src.isConnected
      expectNotConnectedRequest(src)
      check stdioStillOpen()
      src.close()
      src.close()
      check not src.isConnected
      check dst.isConnected
      check dst.ping()
      dst.requestScreenshot("first")
      dst.requestExit(0)
      var status: cint
      let waited = reap(child, status)
      reaped = waited == child
      check waited == child
      check WIFEXITED(status)
      check WEXITSTATUS(status) == 0

    test "newSeq[TuiTestClient](1) is not connected":
      discard alarm(5)
      defer: discard alarm(0)
      var clients = newSeq[TuiTestClient](1)
      checkUnconnected(clients[0])

    test "default(TuiTestClient) is not connected":
      discard alarm(5)
      defer: discard alarm(0)
      var client = default(TuiTestClient)
      checkUnconnected(client)

    test "real connection works and double close is safe":
      discard alarm(10)
      defer: discard alarm(0)
      let path = allocPath()
      let lfd = startServer(path)
      defer:
        discard posix.close(lfd)
        discard unlink(cstring(path))
      let child = fork()
      doAssert child >= 0
      if child == 0:
        try:
          servePing(lfd)
          exitnow(0)
        except Exception:
          exitnow(1)
      var reaped = false
      defer:
        if not reaped:
          discard kill(child, SIGKILL)
          var status: cint
          discard reap(child, status)
      var client = connectHarness(path)
      defer: client.close()
      boundClient(client)
      check client.isConnected
      check client.ping()
      client.close()
      check not client.isConnected
      client.close()
      check not client.isConnected
      expectNotConnectedRequest(client)
      check stdioStillOpen()
      var status: cint
      let waited = reap(child, status)
      reaped = waited == child
      check waited == child
      check WIFEXITED(status)
      check WEXITSTATUS(status) == 0

    test "connection works when standard input is closed":
      discard alarm(10)
      defer: discard alarm(0)
      let path = allocPath()
      let lfd = startServer(path)
      defer:
        discard posix.close(lfd)
        discard unlink(cstring(path))
      let child = fork()
      doAssert child >= 0
      if child == 0:
        discard posix.close(lfd)
        discard alarm(8)
        try:
          # Closing stdin frees descriptor 0, so connect may receive it.
          doAssert posix.close(0) == 0
          var client = connectHarness(path)
          if not client.isConnected: exitnow(20)
          if client.fd < 0 or client.fd > 2: exitnow(24)
          boundClient(client)
          if not client.ping(): exitnow(21)
          let ownedFd = client.fd
          client.close()
          if client.isConnected: exitnow(22)
          if fcntl(ownedFd, F_GETFD) != -1: exitnow(25)
          client.close()
          if client.isConnected: exitnow(23)
          exitnow(0)
        except Exception:
          exitnow(1)
      var reaped = false
      defer:
        if not reaped:
          discard kill(child, SIGKILL)
          var status: cint
          discard reap(child, status)
      servePing(lfd)
      var status: cint
      let waited = reap(child, status)
      reaped = waited == child
      check waited == child
      check WIFEXITED(status)
      check WEXITSTATUS(status) == 0

    test "connected socket is close-on-exec":
      discard alarm(10)
      defer: discard alarm(0)
      let path = allocPath()
      let lfd = startServer(path)
      defer:
        discard posix.close(lfd)
        discard unlink(cstring(path))
      let child = fork()
      doAssert child >= 0
      if child == 0:
        try:
          servePing(lfd)
          exitnow(0)
        except Exception:
          exitnow(1)
      var reaped = false
      defer:
        if not reaped:
          discard kill(child, SIGKILL)
          var status: cint
          discard reap(child, status)
      var client = connectHarness(path)
      defer: client.close()
      boundClient(client)
      let flags = fcntl(client.fd, F_GETFD)
      check flags != -1
      check (flags and FD_CLOEXEC) != 0
      # Close-on-exec must not close the descriptor in a child made by fork
      # without exec: that child still owns the connection.
      let kid = fork()
      doAssert kid >= 0
      if kid == 0:
        if fcntl(client.fd, F_GETFD) == -1: exitnow(1)
        exitnow(0)
      var kidStatus: cint
      let kidWaited = reap(kid, kidStatus)
      check kidWaited == kid
      check WIFEXITED(kidStatus)
      check WEXITSTATUS(kidStatus) == 0
      check client.ping()
      client.close()
      var status: cint
      let waited = reap(child, status)
      reaped = waited == child
      check waited == child
      check WIFEXITED(status)
      check WEXITSTATUS(status) == 0

    test "exec helper does not keep the harness connection":
      # After close, the server must see EOF while an exec'd helper is still
      # running. startProcess is used with default descriptor inheritance:
      # extra fds stay open across exec unless the library set FD_CLOEXEC.
      # The helper is ended only by its Process handle, in every outcome.
      discard alarm(15)
      defer: discard alarm(0)
      let path = allocPath()
      let lfd = startServer(path)
      defer:
        discard posix.close(lfd)
        discard unlink(cstring(path))
      var readyPipe: array[0..1, cint]
      doAssert pipe(readyPipe) == 0
      let child = fork()
      doAssert child >= 0
      if child == 0:
        discard posix.close(readyPipe[0])
        try:
          serveUntilEof(lfd, readyPipe[1])
          exitnow(0)
        except Exception:
          exitnow(1)
      discard posix.close(readyPipe[1])
      var reaped = false
      defer:
        if not reaped:
          discard kill(child, SIGKILL)
          var status: cint
          discard reap(child, status)
        discard posix.close(readyPipe[0])
      var client = connectHarness(path)
      defer: client.close()
      boundClient(client)
      check client.isConnected
      readReady(readyPipe[0])

      let sleepExe = findExe("sleep", followSymlinks = false)
      doAssert sleepExe.len > 0, "sleep executable is required for the exec helper"
      let helper = startProcess(sleepExe, args = @["20"])
      defer:
        try:
          stopOwnedHelper(helper)
        finally:
          close(helper)

      check peekExitCode(helper) < 0
      client.close()
      check not client.isConnected
      var status: cint
      let waited = reap(child, status)
      reaped = waited == child
      check waited == child
      check WIFEXITED(status)
      check WEXITSTATUS(status) == 0
      check peekExitCode(helper) < 0
