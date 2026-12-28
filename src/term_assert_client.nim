## term_assert_client - companion library for child processes coordinating
## with a TermAssert harness.
##
## A child process spawned under TermAssert receives the harness IPC URI in
## the `TERM_ASSERT_URI` environment variable. The child can then call
## `connectHarness()` and request screenshots / a clean exit / a health
## check via tiny line-delimited JSON messages.
##
## This library deliberately avoids any pty / libvterm dependency so
## production app code can ship a "request screenshot under test" hook
## without dragging in the full harness stack.
##
## Wire protocol (line-delimited JSON):
##
## ```text
## -> {"cmd": "screenshot", "label": "main_menu"}
## <- {"ok": true}
## -> {"cmd": "exit", "code": 0}
## <- {"ok": true}
## -> {"cmd": "ping"}
## <- {"ok": true, "pong": true}
## ```
##
## Public API rules
## ----------------
## * `TuiTestClient` owns a Unix-socket FD or a private Windows pipe HANDLE.
## * `=copy` is disabled; `=destroy` releases the FD.
## * No raw `ptr` is exposed.

import std/[json, os, options]
when defined(windows):
  import std/[winlean, widestrs]
else:
  import std/posix

type
  TuiTestClient* = object
    ## Owning handle for one connection to the harness IPC socket.
    when defined(windows):
      pipeHandle: Handle
    else:
      fd*: cint
      ## True only after `connect` has taken ownership of `fd`. A zero-initialised
      ## object (`var c: TuiTestClient`, `default`, a failed connect's `result`,
      ## a moved-from value) has `owned == false` and `fd == 0`, so it is not
      ## connected and `close` / `=destroy` must not touch descriptor 0.
      owned: bool
    closed*: bool

  TuiTestClientError* = object of CatchableError

proc `=copy`*(dest: var TuiTestClient; src: TuiTestClient) {.error.}

when defined(windows):
  const errorBrokenPipe = 109

  proc releasePipe(c: TuiTestClient) =
    if not c.closed and c.pipeHandle != Handle(0) and
        c.pipeHandle != INVALID_HANDLE_VALUE:
      discard closeHandle(c.pipeHandle)

  when defined(gcDestructors):
    proc `=destroy`*(c: TuiTestClient) = releasePipe(c)
  else:
    proc `=destroy`*(c: var TuiTestClient) = releasePipe(c)

  proc raiseWindowsClient(ctx: string; code: OSErrorCode) {.noreturn.} =
    raise newException(TuiTestClientError, ctx & ": " & osErrorMsg(code) &
      " (win32=" & $int(code) & ")")

  proc connectHarness*(uri: string = ""): TuiTestClient =
    var path = uri
    if path.len == 0: path = getEnv("TERM_ASSERT_URI")
    if path.len == 0:
      raise newException(TuiTestClientError,
        "TERM_ASSERT_URI is empty; pass a URI explicitly or run under the harness")
    if path.len < 10 or path[0 .. 8] != "\\\\.\\pipe\\" or '\0' in path:
      raise newException(TuiTestClientError, "URI must name a local Windows pipe")
    let widePath = newWideCString(path)
    let handle = createFileW(widePath, GENERIC_READ or GENERIC_WRITE, 0,
      nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, Handle(0))
    if handle == INVALID_HANDLE_VALUE:
      let code = osLastError()
      raiseWindowsClient("CreateFileW(" & path & ")", code)
    result = TuiTestClient(pipeHandle: handle, closed: false)

  proc isConnected*(c: TuiTestClient): bool {.inline.} =
    not c.closed and c.pipeHandle != Handle(0) and
      c.pipeHandle != INVALID_HANDLE_VALUE

  proc close*(c: var TuiTestClient) =
    releasePipe(c)
    c.pipeHandle = Handle(0)
    c.closed = true

  proc writeAll(handle: Handle; data: string) =
    var offset = 0
    while offset < data.len:
      var count: int32
      let chunk = min(data.len - offset, int(high(int32)))
      if writeFile(handle, unsafeAddr data[offset], int32(chunk), addr count, nil) == 0:
        let code = osLastError()
        raiseWindowsClient("WriteFile", code)
      if count <= 0:
        raise newException(TuiTestClientError, "short write")
      offset += int(count)

  proc readLine(handle: Handle): string =
    result = ""
    for i in 0 ..< 65536:
      var ch: char
      var count: int32
      if readFile(handle, addr ch, 1, addr count, nil) == 0:
        let code = osLastError()
        if int(code) == errorBrokenPipe: return result
        raiseWindowsClient("ReadFile", code)
      if count == 0 or ch == '\n': return result
      result.add ch

  proc sendCmd*(c: var TuiTestClient; payload: JsonNode): JsonNode =
    if not c.isConnected:
      raise newException(TuiTestClientError, "client is not connected")
    writeAll(c.pipeHandle, $payload & "\n")
    let reply = readLine(c.pipeHandle)
    if reply.len == 0:
      raise newException(TuiTestClientError, "harness closed connection")
    try:
      return parseJson(reply)
    except CatchableError as e:
      raise newException(TuiTestClientError,
        "failed to parse harness reply: " & e.msg & " | line=" & reply)
else:
  when defined(gcDestructors):
    proc `=destroy`*(c: TuiTestClient) =
      if c.owned and not c.closed:
        discard posix.close(c.fd)
  else:
    proc `=destroy`*(c: var TuiTestClient) =
      if c.owned and not c.closed:
        discard posix.close(c.fd)

  proc raiseClient(ctx: string) {.noreturn.} =
    raise newException(TuiTestClientError,
      ctx & ": " & osErrorMsg(osLastError()) & " (errno=" & $int(osLastError()) & ")")

  proc connectHarness*(uri: string = ""): TuiTestClient =
    ## Connect to the TermAssert harness socket. Defaults to reading the
    ## URI from `$TERM_ASSERT_URI`. Raises `TuiTestClientError` on connect
    ## failure.
    var path = uri
    if path.len == 0:
      path = getEnv("TERM_ASSERT_URI")
    if path.len == 0:
      raise newException(TuiTestClientError,
        "TERM_ASSERT_URI is empty; pass a URI explicitly or run under the harness")

    let sh = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    if sh.cint == -1:
      raiseClient("socket")
    let s = sh.cint
    # Mark close-on-exec before connect so a program started with exec afterwards
    # does not inherit this descriptor. macOS has no atomic SOCK_CLOEXEC form, so
    # the flag is applied with fcntl; a small window remains between socket() and
    # fcntl() if another thread execs concurrently. errno is saved before close,
    # which can change it.
    let fdFlags = fcntl(s, F_GETFD)
    if fdFlags == -1:
      let e = osLastError()
      discard posix.close(s)
      raise newException(TuiTestClientError,
        "fcntl: " & osErrorMsg(e) & " (errno=" & $int(e) & ")")
    if fcntl(s, F_SETFD, fdFlags or FD_CLOEXEC) == -1:
      let e = osLastError()
      discard posix.close(s)
      raise newException(TuiTestClientError,
        "fcntl: " & osErrorMsg(e) & " (errno=" & $int(e) & ")")
    var addrUn: Sockaddr_un
    addrUn.sun_family = typeof(addrUn.sun_family)(AF_UNIX)
    if path.len >= sizeof(addrUn.sun_path):
      discard posix.close(s)
      raise newException(TuiTestClientError,
        "URI too long for sockaddr_un: " & path)
    copyMem(addr addrUn.sun_path[0], cstring(path), path.len)
    addrUn.sun_path[path.len] = '\0'
    if connect(sh, cast[ptr SockAddr](addr addrUn),
               SockLen(sizeof(addrUn))) == -1:
      let e = osLastError()
      discard posix.close(s)
      raise newException(TuiTestClientError,
        "connect(" & path & "): " & osErrorMsg(e))
    result = TuiTestClient(fd: s, closed: false, owned: true)

  proc isConnected*(c: TuiTestClient): bool {.inline.} =
    c.owned and not c.closed

  proc close*(c: var TuiTestClient) =
    if c.owned and not c.closed:
      discard posix.close(c.fd)
    c.owned = false
    c.fd = -1
    c.closed = true

  proc writeAll(fd: cint; data: string) =
    var off = 0
    while off < data.len:
      let n = posix.write(fd, unsafeAddr data[off], data.len - off)
      if n < 0:
        let e = osLastError()
        if cint(e) == EINTR: continue
        raiseClient("write")
      if n == 0:
        raise newException(TuiTestClientError, "short write")
      off += n

  proc readLine(fd: cint): string =
    ## Read until newline; up to 64 KiB. Used to read the JSON reply.
    result = ""
    var byte0: char
    for i in 0 ..< 65536:
      let n = posix.read(fd, addr byte0, 1)
      if n < 0:
        let e = osLastError()
        if cint(e) == EINTR: continue
        raiseClient("read")
      if n == 0:
        return result
      if byte0 == '\n':
        return result
      result.add byte0

  proc sendCmd*(c: var TuiTestClient; payload: JsonNode): JsonNode =
    ## Send `payload` as one line, read one line back, return the parsed
    ## reply.
    if not c.isConnected:
      raise newException(TuiTestClientError, "client is not connected")
    let line = $payload & "\n"
    writeAll(c.fd, line)
    let reply = readLine(c.fd)
    if reply.len == 0:
      raise newException(TuiTestClientError, "harness closed connection")
    try:
      return parseJson(reply)
    except CatchableError as e:
      raise newException(TuiTestClientError,
        "failed to parse harness reply: " & e.msg & " | line=" & reply)

proc requestScreenshot*(c: var TuiTestClient; label: string) =
  ## Ask the harness to capture the current parsed screen under `label`.
  let reply = c.sendCmd(%*{"cmd": "screenshot", "label": label})
  if not (reply.kind == JObject and reply.hasKey("ok") and reply["ok"].bval):
    raise newException(TuiTestClientError,
      "harness screenshot rejected: " & $reply)

proc requestExit*(c: var TuiTestClient; code: int) =
  ## Tell the harness this process is ready to exit; the harness will
  ## acknowledge and the child can then call `quit(code)`.
  let reply = c.sendCmd(%*{"cmd": "exit", "code": code})
  if not (reply.kind == JObject and reply.hasKey("ok") and reply["ok"].bval):
    raise newException(TuiTestClientError,
      "harness exit rejected: " & $reply)

proc ping*(c: var TuiTestClient): bool =
  ## Health check; returns true if the harness replied with pong.
  let reply = c.sendCmd(%*{"cmd": "ping"})
  result = reply.kind == JObject and reply.hasKey("pong") and
           reply["pong"].bval

# Re-export options for convenience.
export options
