## test_bridge_frame_bounds — the bridge reads WebSocket frames with
## isonim-tui-serve's codec, and its bounds (SEC-587).
##
## The claims, against the production bridge in-process (stub frame source,
## bound on 127.0.0.1), each on its own connection after a good upgrade:
##
##   1. A frame whose announced length passes `MaxWsFramePayload` (the
##      64-bit length with its top bit set, and `MaxWsFramePayload + 1`) is
##      answered with a Close frame of status 1009 at its header: no payload
##      byte is sent.
##   2. A frame with an undefined opcode (0x3, a data opcode; 0xB, a control
##      opcode) or with an RSV bit set is answered with a Close frame of
##      status 1002.
##   3. After each, the bridge still upgrades a new connection and greets it
##      with its `hello` M packet: a refused frame ends only its own
##      connection.
##
## A bridge that ignored a bound would wait for the payload or read the
## frame as data; the client then reads the stub's frames until it gives up
## and finds no Close, so the case fails rather than hangs.
##
## Real stack, no mocks: real sockets, the production bridge.

import std/[asyncdispatch, asyncnet, json, strutils, unittest]

import isonim_render_serve
import ./ws_test_client

proc lengthHeader(length: uint64): string =
  ## A masked binary frame header announcing `length` in the 64-bit form,
  ## with its masking key and no payload.
  result = "\x82\xFF"
  for shift in countdown(56, 0, 8):
    result.add char((length shr uint64(shift)) and 0xFF)
  result.add "\x01\x02\x03\x04"

proc firstByteFrame(b0: int): string =
  ## A whole masked one-byte frame whose first byte (FIN, RSV, opcode) is
  ## `b0`.
  char(b0) & "\x81\x01\x02\x03\x04" & char(ord('x') xor 1)

proc closeStatusAfter(port: int; bytes: string): Future[uint16] {.async.} =
  ## Upgrade, send `bytes`, and read until a Close frame: its status, or 0
  ## when none came.
  let sock = await connectWs(port)
  await sock.send(bytes)
  let state = clientStateFor(sock)
  result = 0
  for i in 0 ..< 50:
    let msg = await recvOneMessage(sock, state)
    if not msg.complete: break
    if msg.opcode == wsOpClose:
      result = decodeCloseStatus(msg.payload)
      break
  sock.close()

proc helloBackend(port: int): Future[string] {.async.} =
  ## The backend the first message of a new connection announces.
  let sock = await connectWs(port)
  let msg = await recvOneMessage(sock, clientStateFor(sock))
  sock.close()
  if not msg.complete: return ""
  result = parseJson(decodeMeta(stringToBytes(msg.payload)).json)[
    "backend"].getStr

suite "isonim-render-serve: WebSocket frame bounds (SEC-587)":

  test "test_bridge_frame_bounds_close_with_1009_and_1002":
    when defined(windows):
      skip()
    else:
      let port = pickPort()
      discard startServer(makeStubConfig(port, backend = "frame-probe"))
      # Positive control first: the bridge greets a good connection.
      check (waitFor helloBackend(port)) == "frame-probe"
      for (label, bytes, status) in [
          ("top-bit length", lengthHeader(1'u64 shl 63), 1009'u16),
          ("MaxWsFramePayload + 1", lengthHeader(uint64(MaxWsFramePayload) + 1), 1009'u16),
          ("undefined control opcode 0xB", firstByteFrame(0x8B), 1002'u16),
          ("undefined data opcode 0x3", firstByteFrame(0x83), 1002'u16),
          ("RSV1 set", firstByteFrame(0xC2), 1002'u16)]:
        checkpoint(label)
        check (waitFor closeStatusAfter(port, bytes)) == status
        # The refusal ended only that connection.
        check (waitFor helloBackend(port)) == "frame-probe"
      for i in 0 .. 5: poll(20)
