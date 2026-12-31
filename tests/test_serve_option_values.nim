## test_serve_option_values — the command line refuses option values that
## cannot be used, and still accepts every value that already worked.
##
## The claims, against the real CLI compiled from `src/`:
##
##   1. `--port` is a whole number from 0 to 65535 (0 lets the kernel
##      pick). `--width`, `--height` and `--fps` are whole numbers from 1
##      up. A missing value, a value that is not a whole number, or a
##      value outside that range ends the program with exit code 1 and
##      one line on standard error that names the option, before anything
##      listens.
##   2. `--address`, `--static` and `--backend` still take a following
##      value; a missing one is refused the same way.
##   3. `--token-file` keeps its optional path.
##   4. Values that already worked keep working: `--port 0`, a free port,
##      `--width 1 --height 1`, `--fps 1`, and a high frame rate.
##
## Real stack, no mocks: the CLI binary compiled from this checkout, real
## sockets, the shared WebSocket client. Compiler arguments are a list, so
## a checkout path with a space is one argument. Every wait for output has
## a deadline and stops the process. The token file lives in a temporary
## folder of this test's own (`XDG_RUNTIME_DIR` / `LOCALAPPDATA` for the
## child) that is removed afterwards.

import std/[asyncdispatch, asyncnet, json, os, osproc, streams, strtabs,
            strutils, tempfiles, times, unittest]

import isonim_render_serve
import ./ws_test_client

when defined(windows):
  import std/winlean
else:
  import std/posix

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits; the healthy path answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_option_values_cli" & ExeExt
    ## Matches the `tests/test_*` ignore pattern.

  ListenPrefix = "isonim-render-serve listening on http://127.0.0.1:"

  TokenPrefix = "isonim-render-serve launch token in "

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc newestSourceTime(): times.Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_render_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc compilerExe(): string =
  result = getCurrentCompilerExe()
  if result.len == 0:
    result = findExe("nim")
  doAssert result.len > 0, "no Nim compiler to build the CLI with"

proc cliBinary(): string =
  ## The CLI compiled from this checkout's `src/`, rebuilt whenever a source
  ## file is newer than the binary. Arguments are a list so a checkout path
  ## with a space stays one argument.
  if not fileExists(CliBinary) or
     newestSourceTime() > getLastModificationTime(CliBinary):
    let nimExe = compilerExe()
    let args = @[
      "c", "-d:release", "--threads:on", "--hints:off", "--warnings:off",
      "--path:" & (RepoRoot / "src"),
      "-o:" & CliBinary,
      RepoRoot / "src" / "isonim_render_serve.nim"]
    let p = startProcess(nimExe, workingDir = RepoRoot, args = args,
                         options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    let exit = p.waitForExit()
    p.close()
    doAssert exit == 0, "failed to build the CLI:\n" & output
  CliBinary

proc childEnv(runtimeDir: string): StringTableRef =
  ## The parent's environment with this test's runtime folder, so a
  ## `--token-file` without a path cannot write into a shared directory.
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  result["XDG_RUNTIME_DIR"] = runtimeDir
  when defined(windows):
    result["LOCALAPPDATA"] = runtimeDir

when defined(windows):
  proc setNonblock(handle: FileHandle) =
    discard handle

  proc readAvail(handle: FileHandle): string =
    var avail: int32 = 0
    if not peekNamedPipe(Handle(handle), nil, 0, nil, addr avail, nil):
      return ""
    if avail <= 0:
      return ""
    result = newString(avail)
    var nread: int32 = 0
    if not readFile(Handle(handle), addr result[0], avail, addr nread, nil):
      return ""
    result.setLen(nread)
else:
  proc setNonblock(handle: FileHandle) =
    let fd = cint(handle)
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0:
      discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)

  proc readAvail(handle: FileHandle): string =
    var buf: array[4096, char]
    let n = posix.read(cint(handle), addr buf[0], buf.len)
    if n <= 0:
      return ""
    result = newString(n)
    copyMem(addr result[0], addr buf[0], n)

proc stopProcess(p: Process) =
  ## End `p` if it is still running, then wait with a bound so a stuck
  ## child cannot hang the suite.
  if p.peekExitCode() == -1:
    p.terminate()
    let deadline = epochTime() + 2.0
    while p.peekExitCode() == -1 and epochTime() < deadline:
      sleep(10)
    if p.peekExitCode() == -1:
      p.kill()
      discard p.waitForExit(1_000)
  else:
    discard p.waitForExit(1_000)

type
  CliRun = object
    stdoutText: string
    stderrText: string
    exitCode: int
    timedOut: bool
    listening: bool

proc drain(p: Process; stdoutText, stderrText: var string) =
  stdoutText.add readAvail(p.outputHandle())
  stderrText.add readAvail(p.errorHandle())

proc runCli(exe: string; args: openArray[string]; runtimeDir: string;
            waitForListen: bool): CliRun =
  ## Start the CLI. When `waitForListen` is false, wait until it exits.
  ## When true, wait until it prints the listening line or exits. Either
  ## wait ends at `ReplyTimeoutMs` and then stops the process.
  # Default `startProcess` options merge stderr into stdout; keep them
  # apart so a refusal can be read from standard error alone.
  let p = startProcess(exe, workingDir = RepoRoot, args = args,
                       env = childEnv(runtimeDir), options = {})
  setNonblock(p.outputHandle())
  setNonblock(p.errorHandle())
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  var stdoutText = ""
  var stderrText = ""
  var timedOut = false
  while true:
    drain(p, stdoutText, stderrText)
    let code = p.peekExitCode()
    if waitForListen and ListenPrefix in stdoutText:
      break
    if code != -1:
      drain(p, stdoutText, stderrText)
      break
    if epochTime() >= deadline:
      timedOut = true
      break
    sleep(10)
  let listening = ListenPrefix in stdoutText
  if p.peekExitCode() == -1:
    stopProcess(p)
    drain(p, stdoutText, stderrText)
  else:
    discard p.waitForExit(1_000)
    drain(p, stdoutText, stderrText)
  result = CliRun(
    stdoutText: stdoutText,
    stderrText: stderrText,
    exitCode: p.peekExitCode(),
    timedOut: timedOut,
    listening: listening)
  p.close()

proc oneLine(text: string): string =
  result = text.strip(chars = {'\n', '\r'})
  doAssert '\n' notin result and '\r' notin result

proc stderrLines(text: string): seq[string] =
  for line in text.splitLines():
    if line.len > 0:
      result.add line

proc boundPortFromListenLine(stdoutText: string): int =
  for line in stdoutText.splitLines():
    if line.startsWith(ListenPrefix):
      let rest = line[ListenPrefix.len .. ^1]
      let portText = rest.split(' ')[0]
      return parseInt(portText)
  raise newException(ValueError, "no listening line in: " & stdoutText)

proc hasLine(text, prefix: string): bool =
  ## Whether `text` holds a complete line that starts with `prefix`.
  let at = text.find(prefix)
  at >= 0 and text.find('\n', at) >= 0

proc startListening(exe: string; args: openArray[string];
                    runtimeDir: string): tuple[run: CliRun, procHandle: Process] =
  ## Start the CLI and leave it running once the listening line and the
  ## token line after it are in: the CLI flushes them one by one, so a
  ## reader that stops at the first may miss the second. Every caller
  ## passes `--token-file`.
  ## The caller must `stopProcess` and `close` the handle.
  let p = startProcess(exe, workingDir = RepoRoot, args = args,
                       env = childEnv(runtimeDir), options = {})
  setNonblock(p.outputHandle())
  setNonblock(p.errorHandle())
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  var stdoutText = ""
  var stderrText = ""
  var timedOut = false
  while true:
    drain(p, stdoutText, stderrText)
    if hasLine(stdoutText, ListenPrefix) and hasLine(stdoutText, TokenPrefix):
      break
    if p.peekExitCode() != -1:
      drain(p, stdoutText, stderrText)
      break
    if epochTime() >= deadline:
      timedOut = true
      break
    sleep(10)
  result = (
    CliRun(stdoutText: stdoutText, stderrText: stderrText,
           exitCode: p.peekExitCode(), timedOut: timedOut,
           listening: ListenPrefix in stdoutText),
    p)

proc helloAndFrame(port: int; token: string): Future[tuple[
    hello: JsonNode, frame: Frame]] {.async.} =
  # The deadline covers the opening handshake too: a CLI that accepts the
  # connection and never answers must not hold the suite.
  let connecting = connectWs(port, token)
  if not await withTimeout(connecting, ReplyTimeoutMs):
    raise newException(IOError, "no WebSocket handshake from the CLI in time")
  let sock = connecting.read()
  let state = clientStateFor(sock)
  var hello: JsonNode
  var frame: Frame
  var sawHello = false
  var sawFrame = false
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  while (not sawHello or not sawFrame) and epochTime() < deadline:
    let remaining = max(1, int((deadline - epochTime()) * 1000.0))
    let msgFut = recvOneMessage(sock, state)
    if not await withTimeout(msgFut, remaining):
      msgFut.callback = proc () = discard
      break
    let msg = msgFut.read()
    if not msg.complete:
      break
    if msg.opcode != wsOpBinary:
      continue
    let raw = stringToBytes(msg.payload)
    case peekPacketKind(raw)
    of pkMeta:
      let meta = parseJson(decodeMeta(raw).json)
      if meta["type"].getStr == "hello":
        hello = meta
        sawHello = true
    of pkFrame:
      doAssert sawHello, "F packet arrived before hello"
      frame = decodeFrame(raw)
      sawFrame = true
    else:
      discard
  sock.close()
  doAssert sawHello, "no hello from the CLI"
  doAssert sawFrame, "no frame from the CLI"
  result = (hello, frame)

proc expectRejected(exe, runtimeDir, option: string;
                    args: openArray[string]) =
  checkpoint("args: " & $args)
  let run = runCli(exe, args, runtimeDir, waitForListen = false)
  check not run.timedOut
  check run.exitCode == 1
  check not run.listening
  check ListenPrefix notin run.stdoutText
  let lines = stderrLines(run.stderrText)
  check lines.len == 1
  if lines.len == 1:
    check option in lines[0]
    check "Error: unhandled exception" notin lines[0]
    discard oneLine(lines[0])

proc startOnFreePort(exe, runtimeDir: string;
                     extra: openArray[string]): tuple[
                       port: int, tokenFile: string, run: CliRun,
                       procHandle: Process] =
  ## Bind a free port. If the port was free a moment ago and the bind
  ## fails, pick another one.
  const Attempts = 8
  for attempt in 1 .. Attempts:
    let port = pickPort()
    let tokenFile = runtimeDir / ("launch-" & $attempt & ".token")
    var args = @["--port", $port, "--token-file", tokenFile]
    for a in extra:
      args.add a
    let started = startListening(exe, args, runtimeDir)
    if started.run.listening:
      let bound = boundPortFromListenLine(started.run.stdoutText)
      if bound == port:
        return (port, tokenFile, started.run, started.procHandle)
      stopProcess(started.procHandle)
      started.procHandle.close()
      raise newException(ValueError,
        "CLI listened on port " & $bound & " after --port " & $port)
    stopProcess(started.procHandle)
    started.procHandle.close()
    checkpoint("port " & $port & " bind failed, picking another")
  raise newException(OSError, "could not bind a free port after retries")

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-render-serve: command-line option values":

  test "bad --port values are refused before listen":
    let exe = cliBinary()
    let dir = createTempDir("isonim-render-serve-opt-", "")
    defer: removeDir(dir)
    expectRejected(exe, dir, "--port", ["--port", "70000"])
    expectRejected(exe, dir, "--port", ["--port", "-1"])
    expectRejected(exe, dir, "--port", ["--port", "65536"])
    expectRejected(exe, dir, "--port", ["--port"])
    expectRejected(exe, dir, "--port", ["--port", "abc"])

  test "bad --fps values are refused before listen":
    let exe = cliBinary()
    let dir = createTempDir("isonim-render-serve-opt-", "")
    defer: removeDir(dir)
    expectRejected(exe, dir, "--fps", ["--port", "0", "--fps", "0"])
    expectRejected(exe, dir, "--fps", ["--port", "0", "--fps", "-1"])
    expectRejected(exe, dir, "--fps", ["--fps"])
    expectRejected(exe, dir, "--fps", ["--fps", "nope"])

  test "bad --width and --height values are refused before listen":
    let exe = cliBinary()
    let dir = createTempDir("isonim-render-serve-opt-", "")
    defer: removeDir(dir)
    expectRejected(exe, dir, "--width", ["--port", "0", "--width", "0"])
    expectRejected(exe, dir, "--height", ["--port", "0", "--height", "0"])
    expectRejected(exe, dir, "--width", ["--port", "0", "--width", "-1"])
    expectRejected(exe, dir, "--height", ["--port", "0", "--height", "-1"])
    expectRejected(exe, dir, "--width", ["--width"])
    expectRejected(exe, dir, "--height", ["--height"])
    expectRejected(exe, dir, "--width", ["--width", "xyz"])
    expectRejected(exe, dir, "--height", ["--height", "nope"])

  test "missing values for --address --static --backend are refused":
    let exe = cliBinary()
    let dir = createTempDir("isonim-render-serve-opt-", "")
    defer: removeDir(dir)
    expectRejected(exe, dir, "--address", ["--address"])
    expectRejected(exe, dir, "--static", ["--static"])
    expectRejected(exe, dir, "--backend", ["--backend"])

  test "good values still listen: port 0, a free port, 1x1, fps 1":
    let exe = cliBinary()
    let dir = createTempDir("isonim-render-serve-opt-", "")
    defer: removeDir(dir)

    block portZero:
      let tokenFile = dir / "port0.token"
      let started = startListening(exe,
        ["--port", "0", "--token-file", tokenFile], dir)
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check not started.run.timedOut
      check started.run.listening
      check started.run.stdoutText.contains(" (stub 256x256 @ 5 fps)")
      let port = boundPortFromListenLine(started.run.stdoutText)
      check port != 0
      check fileExists(tokenFile)

    block freePort:
      let started = startOnFreePort(exe, dir, [])
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check started.run.listening
      check boundPortFromListenLine(started.run.stdoutText) == started.port
      check fileExists(started.tokenFile)

    block oneByOne:
      let tokenFile = dir / "one.token"
      let started = startListening(exe,
        ["--port", "0", "--width", "1", "--height", "1",
         "--token-file", tokenFile], dir)
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check started.run.listening
      check " (stub 1x1 @ 5 fps)" in started.run.stdoutText
      let port = boundPortFromListenLine(started.run.stdoutText)
      let token = readFile(tokenFile).strip()
      let got = waitFor helloAndFrame(port, token)
      check got.hello["initialSize"]["width"].getInt == 1
      check got.hello["initialSize"]["height"].getInt == 1
      check got.frame.width == 1
      check got.frame.height == 1
      check got.frame.pixels.len == 4

    block fpsOne:
      let tokenFile = dir / "fps1.token"
      let started = startListening(exe,
        ["--port", "0", "--fps", "1", "--token-file", tokenFile], dir)
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check started.run.listening
      check " @ 1 fps)" in started.run.stdoutText
      let port = boundPortFromListenLine(started.run.stdoutText)
      let token = readFile(tokenFile).strip()
      let got = waitFor helloAndFrame(port, token)
      check got.frame.width == 256
      check got.frame.height == 256

    block highFps:
      let tokenFile = dir / "fps1000.token"
      let started = startListening(exe,
        ["--port", "0", "--fps", "1000", "--token-file", tokenFile], dir)
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check started.run.listening
      check " @ 1000 fps)" in started.run.stdoutText

  test "--token-file keeps its optional path":
    let exe = cliBinary()
    let dir = createTempDir("isonim-render-serve-opt-", "")
    defer: removeDir(dir)

    block omittedPath:
      let started = startListening(exe, ["--port", "0", "--token-file"], dir)
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check started.run.listening
      var found = ""
      for kind, path in walkDir(dir):
        if kind == pcFile and path.endsWith(".token"):
          found = path
      check found.len > 0
      check fileExists(found)
      check TokenPrefix in started.run.stdoutText

    block pathThenOtherOption:
      let started = startListening(exe,
        ["--token-file", "--port", "0"], dir)
      defer:
        stopProcess(started.procHandle)
        started.procHandle.close()
      check started.run.listening
      check TokenPrefix in started.run.stdoutText
