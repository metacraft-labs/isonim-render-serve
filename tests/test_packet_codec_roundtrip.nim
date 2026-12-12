## test_packet_codec_roundtrip — F/M/I codec round-trip + reserved-
## bits-zero enforcement.
##
## *Claim.* The byte layout the codec produces matches the RS-M0
## spec exactly: tag byte, little-endian length fields, RGBA8888
## row-major payload for full frames, diff-rect layout for diff
## frames. Re-encoding a decoded packet yields byte-identical bytes.
##
## *How.* Build representative F/M/I packets, encode → decode →
## re-encode, assert byte parity. Then poison reserved flag bits and
## assert `PacketProtocolError`.

import std/[json, unittest]

import isonim_render_serve

proc u32le(v: uint32): seq[byte] =
  @[byte(v and 0xFF), byte((v shr 8) and 0xFF),
    byte((v shr 16) and 0xFF), byte((v shr 24) and 0xFF)]

proc rawF(flags: uint8; width, height: uint32;
          payload: seq[byte]): seq[byte] =
  ## Hand-built F packet whose header `length` matches `payload`.
  result = @[byte('F'), flags]
  result.add u32le(width)
  result.add u32le(height)
  result.add u32le(uint32(payload.len))
  result.add payload

proc rawRect(x, y, w, h, length: uint32; pixels: seq[byte]): seq[byte] =
  ## One diff-payload rect: header fields as given, then `pixels`.
  result = u32le(x)
  result.add u32le(y)
  result.add u32le(w)
  result.add u32le(h)
  result.add u32le(length)
  result.add pixels

proc rawText(tag: char; body: string): seq[byte] =
  ## Hand-built M / I packet: tag + u32 LE length + body bytes.
  result = @[byte(tag)]
  result.add u32le(uint32(body.len))
  for ch in body: result.add byte(ch)

suite "isonim-render-serve: F/M/I codec":

  test "F full-frame byte layout (header offsets)":
    let f = Frame(kind: fkFull,
                  flags: FrameFlags(isDiff: false, isVideo: false),
                  width: 2, height: 2,
                  pixels: @[byte 0xFF, 0x00, 0x00, 0xFF,   # red
                            byte 0x00, 0xFF, 0x00, 0xFF,   # green
                            byte 0x00, 0x00, 0xFF, 0xFF,   # blue
                            byte 0x80, 0x80, 0x80, 0xFF])  # gray
    let enc = encodeFrame(f)
    # 'F' + flags + 4u32 + 4u32 + 4u32 + 16 = 14 header bytes + 16
    check enc.len == 14 + 16
    check enc[0] == byte('F')
    check enc[1] == 0  # full RGBA, no reserved bits
    # width = 2 LE
    check enc[2] == 2
    check enc[3] == 0
    check enc[4] == 0
    check enc[5] == 0
    # height = 2 LE
    check enc[6] == 2
    check enc[7] == 0
    # length = 16 LE
    check enc[10] == 16
    check enc[11] == 0

  test "F full-frame encode → decode → re-encode is byte-identical":
    var pixels = newSeq[byte](64 * 32 * 4)
    for i in 0 ..< pixels.len: pixels[i] = byte(i and 0xFF)
    let f = Frame(kind: fkFull,
                  flags: FrameFlags(isDiff: false, isVideo: false),
                  width: 64, height: 32, pixels: pixels)
    let enc1 = encodeFrame(f)
    let dec = decodeFrame(enc1)
    check dec.kind == fkFull
    check dec.width == 64
    check dec.height == 32
    check dec.pixels.len == 64 * 32 * 4
    check dec.pixels == pixels
    let enc2 = encodeFrame(dec)
    check enc1 == enc2

  test "F diff-frame encode → decode → re-encode is byte-identical":
    let r1 = DirtyRect(x: 0, y: 0, w: 2, h: 2,
                       pixels: @[byte 1,2,3,4, 5,6,7,8,
                                 9,10,11,12, 13,14,15,16])
    let r2 = DirtyRect(x: 10, y: 5, w: 1, h: 1,
                       pixels: @[byte 0xAA, 0xBB, 0xCC, 0xDD])
    let f = Frame(kind: fkDiff,
                  flags: FrameFlags(isDiff: true, isVideo: false),
                  width: 256, height: 256, rects: @[r1, r2])
    let enc1 = encodeFrame(f)
    let dec = decodeFrame(enc1)
    check dec.kind == fkDiff
    check dec.width == 256
    check dec.height == 256
    check dec.rects.len == 2
    check dec.rects[0].x == 0
    check dec.rects[0].y == 0
    check dec.rects[0].w == 2
    check dec.rects[0].h == 2
    check dec.rects[1].x == 10
    check dec.rects[1].y == 5
    let enc2 = encodeFrame(dec)
    check enc1 == enc2

  test "F reserved flag bits != 0 raise PacketProtocolError":
    let f = Frame(kind: fkFull,
                  flags: FrameFlags(isDiff: false, isVideo: false),
                  width: 1, height: 1, pixels: @[byte 1, 2, 3, 4])
    var bytes = encodeFrame(f)
    # Set reserved bit 2 in the flag byte.
    bytes[1] = bytes[1] or 0x04'u8
    expect PacketProtocolError:
      discard decodeFrame(bytes)

  test "F isVideo bit is rejected at protocolVersion=1":
    let f = Frame(kind: fkFull,
                  flags: FrameFlags(isDiff: false, isVideo: false),
                  width: 1, height: 1, pixels: @[byte 1, 2, 3, 4])
    var bytes = encodeFrame(f)
    bytes[1] = bytes[1] or 0x02'u8  # isVideo
    expect PacketProtocolError:
      discard decodeFrame(bytes)

  test "F full-frame payload length mismatch raises":
    let f = Frame(kind: fkFull,
                  flags: FrameFlags(isDiff: false, isVideo: false),
                  width: 2, height: 2, pixels: newSeq[byte](16))
    var bytes = encodeFrame(f)
    # Corrupt the length field to claim 20 bytes (vs 16 actual).
    bytes[10] = 20
    expect PacketProtocolError:
      discard decodeFrame(bytes)

  test "M hello packet round-trip preserves JSON":
    let hello = buildHelloJson("stub", 256, 256)
    let m = MetaPacket(json: hello)
    let enc1 = encodeMeta(m)
    let dec = decodeMeta(enc1)
    check dec.json == hello
    let enc2 = encodeMeta(dec)
    check enc1 == enc2
    # Sanity-check the JSON structure.
    let node = parseJson(dec.json)
    check node["type"].getStr == "hello"
    check node["protocolVersion"].getInt == 1
    check node["backend"].getStr == "stub"
    check node["capabilities"]["diffRegions"].getBool == true
    check node["initialSize"]["width"].getInt == 256

  test "M packet byte layout (tag + LE length)":
    let m = MetaPacket(json: "{\"type\":\"resize\",\"width\":640,\"height\":480}")
    let enc = encodeMeta(m)
    check enc[0] == byte('M')
    # length is m.json.len, little-endian
    check enc[1] == byte(m.json.len and 0xFF)
    check enc[2] == byte((m.json.len shr 8) and 0xFF)
    check enc[3] == 0
    check enc[4] == 0

  test "I packet round-trip for every event variant":
    let events = @[
      InputEvent(kind: iekKey, keyAction: kaDown,
                 key: "a", code: "KeyA",
                 keyModifiers: Modifiers(ctrl: false, shift: true,
                                         alt: false, meta: false),
                 repeat: false),
      InputEvent(kind: iekMouse, mouseAction: maClick,
                 button: 2, mouseX: 100, mouseY: 200,
                 mouseModifiers: Modifiers()),
      InputEvent(kind: iekScroll, scrollX: 10, scrollY: 20,
                 deltaX: 0, deltaY: -120, scrollModifiers: Modifiers()),
      InputEvent(kind: iekResize, width: 1024, height: 768),
      InputEvent(kind: iekFocus, focused: true),
    ]
    for ev in events:
      let ipkt = encodeInputEvent(ev)
      let enc1 = encodeInput(ipkt)
      let dec = decodeInput(enc1)
      check dec.json == ipkt.json
      let enc2 = encodeInput(dec)
      check enc1 == enc2
      let parsed = decodeInputEvent(dec)
      check parsed.kind == ev.kind

  test "I packet decode preserves all key fields":
    let ev = InputEvent(kind: iekKey, keyAction: kaPress,
                        key: "Enter", code: "Enter",
                        keyModifiers: Modifiers(ctrl: true, shift: false,
                                                alt: false, meta: true),
                        repeat: true)
    let ipkt = encodeInputEvent(ev)
    let dec = decodeInputEvent(ipkt)
    check dec.kind == iekKey
    check dec.keyAction == kaPress
    check dec.key == "Enter"
    check dec.code == "Enter"
    check dec.keyModifiers.ctrl == true
    check dec.keyModifiers.meta == true
    check dec.keyModifiers.shift == false
    check dec.repeat == true

  test "I packet decode preserves all mouse fields":
    let ev = InputEvent(kind: iekMouse, mouseAction: maMove,
                        button: 1, mouseX: 321, mouseY: 654,
                        mouseModifiers: Modifiers(ctrl: false, shift: true,
                                                  alt: false, meta: false))
    let ipkt = encodeInputEvent(ev)
    let dec = decodeInputEvent(ipkt)
    check dec.kind == iekMouse
    check dec.mouseAction == maMove
    check dec.button == 1
    check dec.mouseX == 321
    check dec.mouseY == 654
    check dec.mouseModifiers.shift == true

  test "I packet with unknown type raises PacketProtocolError":
    let ipkt = InputPacket(json: "{\"type\":\"telepathy\"}")
    expect PacketProtocolError:
      discard decodeInputEvent(ipkt)

  test "I packet with malformed JSON raises PacketProtocolError":
    let ipkt = InputPacket(json: "{not json")
    expect PacketProtocolError:
      discard decodeInputEvent(ipkt)

  test "peekPacketKind identifies tag bytes":
    check peekPacketKind(@[byte('F'), 0, 0, 0, 0]) == pkFrame
    check peekPacketKind(@[byte('M'), 0, 0, 0, 0]) == pkMeta
    check peekPacketKind(@[byte('I'), 0, 0, 0, 0]) == pkInput
    expect PacketProtocolError:
      discard peekPacketKind(@[byte('Z')])

  test "decodeMeta rejects wrong tag byte":
    let bogus = @[byte('X'), 0, 0, 0, 0]
    expect PacketProtocolError:
      discard decodeMeta(bogus)

  test "F flag byte: bit 0 is isDiff, bit 1 is isVideo":
    check encodeFrameFlags(FrameFlags()) == 0x00'u8
    check encodeFrameFlags(FrameFlags(isDiff: true)) == 0x01'u8
    check encodeFrameFlags(FrameFlags(isVideo: true)) == 0x02'u8
    check encodeFrameFlags(FrameFlags(isDiff: true, isVideo: true)) == 0x03'u8
    check decodeFrameFlags(0x00'u8) == FrameFlags()
    check decodeFrameFlags(0x01'u8) == FrameFlags(isDiff: true)
    check decodeFrameFlags(0x02'u8) == FrameFlags(isVideo: true)
    check decodeFrameFlags(0x03'u8) == FrameFlags(isDiff: true, isVideo: true)

  test "F every reserved flag bit (2..7) raises PacketProtocolError":
    for bit in 2 .. 7:
      expect PacketProtocolError:
        discard decodeFrameFlags(uint8(1 shl bit))
      expect PacketProtocolError:
        discard decodeFrame(rawF(uint8(1 shl bit), 0, 0, @[]))

  test "F flag byte follows the frame kind, not the flags field":
    let diff = Frame(kind: fkDiff, flags: FrameFlags(isDiff: false),
                     width: 4, height: 4, rects: @[])
    check encodeFrame(diff)[1] == 0x01'u8
    let full = Frame(kind: fkFull, flags: FrameFlags(isDiff: true),
                     width: 1, height: 1, pixels: @[byte 1, 2, 3, 4])
    check encodeFrame(full)[1] == 0x00'u8

  test "F u32 fields are little-endian over all four bytes":
    # A zero-height full frame has an empty payload, so its width can
    # use every byte of the u32 without allocating pixels.
    let wide = Frame(kind: fkFull, width: 0x0A0B0C0D, height: 0,
                     pixels: @[])
    let enc = encodeFrame(wide)
    check enc[2 .. 5] == @[byte 0x0D, 0x0C, 0x0B, 0x0A]
    check decodeFrame(enc).width == 0x0A0B0C0D
    # Diff rect coordinates are not bounded by the frame size on the
    # wire; every byte of each u32 must survive the round trip.
    let r = DirtyRect(x: 0x01020304, y: 0x7F00FF01, w: 1, h: 1,
                      pixels: @[byte 9, 8, 7, 6])
    let f = Frame(kind: fkDiff, width: 1, height: 1, rects: @[r])
    let dec = decodeFrame(encodeFrame(f))
    check dec.rects[0].x == 0x01020304
    check dec.rects[0].y == 0x7F00FF01

  test "F diff rect keeps distinct width and height":
    let r = DirtyRect(x: 1, y: 2, w: 3, h: 1, pixels: newSeq[byte](12))
    let f = Frame(kind: fkDiff, width: 8, height: 8, rects: @[r])
    let dec = decodeFrame(encodeFrame(f))
    check dec.rects[0].w == 3
    check dec.rects[0].h == 1
    let tall = DirtyRect(x: 1, y: 2, w: 1, h: 3, pixels: newSeq[byte](12))
    let dec2 = decodeFrame(encodeFrame(
      Frame(kind: fkDiff, width: 8, height: 8, rects: @[tall])))
    check dec2.rects[0].w == 1
    check dec2.rects[0].h == 3

  test "encodeFrame rejects pixel buffers of the wrong length":
    expect PacketProtocolError:
      discard encodeFrame(Frame(kind: fkFull, width: 1, height: 1,
                                pixels: newSeq[byte](8)))
    expect PacketProtocolError:
      discard encodeFrame(Frame(kind: fkFull, width: 1, height: 1,
                                pixels: newSeq[byte](3)))
    expect PacketProtocolError:
      discard encodeFrame(Frame(kind: fkDiff, width: 4, height: 4,
        rects: @[DirtyRect(x: 0, y: 0, w: 1, h: 1,
                           pixels: newSeq[byte](8))]))

  test "F header-only packet (0x0 full frame) is the shortest valid one":
    let enc = encodeFrame(Frame(kind: fkFull, width: 0, height: 0,
                                pixels: @[]))
    check enc.len == 14
    let dec = decodeFrame(enc)
    check dec.kind == fkFull
    check dec.pixels.len == 0

  test "F buffers shorter than the 14-byte header raise":
    let full = encodeFrame(Frame(kind: fkFull, width: 0, height: 0,
                                 pixels: @[]))
    for n in 0 ..< 14:
      expect PacketProtocolError:
        discard decodeFrame(full[0 ..< n])

  test "F decode rejects a wrong tag byte":
    var bytes = rawF(0, 0, 0, @[])
    bytes[0] = byte('M')
    expect PacketProtocolError:
      discard decodeFrame(bytes)

  test "F decode rejects bytes beyond the header's length":
    var bytes = rawF(0, 1, 1, @[byte 1, 2, 3, 4])
    bytes.add 0
    expect PacketProtocolError:
      discard decodeFrame(bytes)

  test "F full frame whose length disagrees with width*height*4 raises":
    # The header length matches the buffer, but not the dimensions.
    expect PacketProtocolError:
      discard decodeFrame(rawF(0, 2, 2, newSeq[byte](12)))
    expect PacketProtocolError:
      discard decodeFrame(rawF(0, 1, 1, newSeq[byte](8)))

  test "F diff payload shorter than its u32 count raises":
    for n in 0 .. 3:
      expect PacketProtocolError:
        discard decodeFrame(rawF(0x01, 4, 4, newSeq[byte](n)))

  test "F diff rect header cut short raises":
    var payload = u32le(1)
    payload.add newSeq[byte](12) # 12 of the 20 header bytes
    expect PacketProtocolError:
      discard decodeFrame(rawF(0x01, 4, 4, payload))

  test "F diff rect with an empty pixel block may end the packet":
    var payload = u32le(2)
    payload.add rawRect(0, 0, 1, 1, 4, @[byte 1, 2, 3, 4])
    payload.add rawRect(3, 3, 0, 0, 0, @[])
    let dec = decodeFrame(rawF(0x01, 4, 4, payload))
    check dec.rects.len == 2
    check dec.rects[0].pixels == @[byte 1, 2, 3, 4]
    check dec.rects[1].w == 0
    check dec.rects[1].pixels.len == 0

  test "F diff rect length must equal w*h*4":
    var payload = u32le(1)
    payload.add rawRect(0, 0, 1, 1, 8, newSeq[byte](8))
    expect PacketProtocolError:
      discard decodeFrame(rawF(0x01, 4, 4, payload))

  test "F diff rect pixels cut short raise":
    var payload = u32le(1)
    payload.add rawRect(0, 0, 1, 1, 4, @[byte 1, 2])
    expect PacketProtocolError:
      discard decodeFrame(rawF(0x01, 4, 4, payload))

  test "F diff payload with bytes after the last rect raises":
    var payload = u32le(0)
    payload.add @[byte 0, 0, 0, 0]
    expect PacketProtocolError:
      discard decodeFrame(rawF(0x01, 4, 4, payload))
    var payload1 = u32le(1)
    payload1.add rawRect(0, 0, 1, 1, 4, @[byte 1, 2, 3, 4])
    payload1.add 0
    expect PacketProtocolError:
      discard decodeFrame(rawF(0x01, 4, 4, payload1))

  test "I packet byte layout (tag + LE length)":
    let ipkt = InputPacket(json: "{\"type\":\"focus\",\"focused\":true}")
    let enc = encodeInput(ipkt)
    check enc == rawText('I', ipkt.json)

  test "M and I decode reject short, mistagged and overlong buffers":
    for n in 0 .. 4:
      expect PacketProtocolError:
        discard decodeMeta(rawText('M', "")[0 ..< n])
      expect PacketProtocolError:
        discard decodeInput(rawText('I', "")[0 ..< n])
    check decodeMeta(rawText('M', "")).json == ""
    check decodeInput(rawText('I', "")).json == ""
    expect PacketProtocolError:
      discard decodeInput(rawText('M', "{}"))
    expect PacketProtocolError:
      discard decodeMeta(rawText('M', "{}") & @[byte('x')])
    expect PacketProtocolError:
      discard decodeInput(rawText('I', "{}") & @[byte('x')])
    expect PacketProtocolError:
      discard decodeMeta(rawText('M', "{}")[0 .. 5])
    expect PacketProtocolError:
      discard decodeInput(rawText('I', "{}")[0 .. 5])

  test "peekPacketKind rejects an empty buffer":
    expect PacketProtocolError:
      discard peekPacketKind(newSeq[byte]())

  test "bytesToString / stringToBytes are exact inverses":
    let bytes = @[byte('F'), 0x00, 0xFF, 0x7F, byte('I')]
    let s = bytesToString(bytes)
    check s.len == 5
    check s[0] == 'F'
    check s[4] == 'I'
    check stringToBytes(s) == bytes
    check stringToBytes("MI") == @[byte('M'), byte('I')]

  test "I modifiers: each flag reads its own key; false stays false":
    let a = decodeInputEvent(InputPacket(json:
      """{"type":"mouse","action":"down","modifiers":""" &
      """{"ctrl":true,"shift":false,"alt":false,"meta":true}}"""))
    check a.mouseModifiers == Modifiers(ctrl: true, meta: true)
    let b = decodeInputEvent(InputPacket(json:
      """{"type":"mouse","action":"down","modifiers":""" &
      """{"ctrl":false,"shift":true,"alt":true,"meta":false}}"""))
    check b.mouseModifiers == Modifiers(shift: true, alt: true)

  test "I modifiers that are not an object read as no modifiers":
    let ev = decodeInputEvent(InputPacket(json:
      """{"type":"key","action":"down","modifiers":["ctrl"]}"""))
    check ev.keyModifiers == Modifiers()

  test "I action strings map to their own actions":
    proc keyAct(s: string): KeyAction =
      decodeInputEvent(InputPacket(json:
        """{"type":"key","action":"""" & s & """"}""")).keyAction
    proc mouseAct(s: string): MouseAction =
      decodeInputEvent(InputPacket(json:
        """{"type":"mouse","action":"""" & s & """"}""")).mouseAction
    proc kbAct(s: string): KeyboardAction =
      decodeInputEvent(InputPacket(json:
        """{"type":"keyboard","action":"""" & s & """"}""")).keyboardAction
    check keyAct("down") == kaDown
    check keyAct("up") == kaUp
    check keyAct("press") == kaPress
    check mouseAct("down") == maDown
    check mouseAct("up") == maUp
    check mouseAct("move") == maMove
    check mouseAct("click") == maClick
    check kbAct("down") == kbaDown
    check kbAct("up") == kbaUp
    check kbAct("repeat") == kbaRepeat

  test "I JSON that is not an object with a string type raises":
    for body in ["[1, 2]", "\"key\"", "{}", "{\"type\":5}",
                 "{\"action\":\"down\"}"]:
      expect PacketProtocolError:
        discard decodeInputEvent(InputPacket(json: body))

  test "I required fields: a missing one raises PacketProtocolError":
    for body in ["{\"type\":\"key\",\"key\":\"a\"}",
                 "{\"type\":\"mouse\",\"x\":1}",
                 "{\"type\":\"resize\",\"width\":10}",
                 "{\"type\":\"resize\",\"height\":10}",
                 "{\"type\":\"focus\"}",
                 "{\"type\":\"focus\",\"focused\":1}"]:
      expect PacketProtocolError:
        discard decodeInputEvent(InputPacket(json: body))

  test "I optional fields default to empty / zero / false":
    let k = decodeInputEvent(InputPacket(json:
      """{"type":"key","action":"down"}"""))
    check k.key == ""
    check k.code == ""
    check k.repeat == false
    check k.keyModifiers == Modifiers()
    let m = decodeInputEvent(InputPacket(json:
      """{"type":"mouse","action":"move"}"""))
    check m.button == 0
    check m.mouseX == 0
    check m.mouseY == 0
    let s = decodeInputEvent(InputPacket(json: """{"type":"scroll"}"""))
    check s.scrollX == 0
    check s.scrollY == 0
    check s.deltaX == 0
    check s.deltaY == 0

  test "I decode keeps every field of each event apart":
    let k = decodeInputEvent(InputPacket(json:
      """{"type":"key","action":"up","key":"a","code":"KeyA",""" &
      """"repeat":true}"""))
    check k.key == "a"
    check k.code == "KeyA"
    check k.repeat
    let s = decodeInputEvent(InputPacket(json:
      """{"type":"scroll","x":1,"y":2,"deltaX":3,"deltaY":4,""" &
      """"modifiers":{"alt":true}}"""))
    check s.scrollX == 1
    check s.scrollY == 2
    check s.deltaX == 3
    check s.deltaY == 4
    check s.scrollModifiers == Modifiers(alt: true)
    let r = decodeInputEvent(InputPacket(json:
      """{"type":"resize","width":640,"height":480}"""))
    check r.width == 640
    check r.height == 480
    let f = decodeInputEvent(InputPacket(json:
      """{"type":"focus","focused":false}"""))
    check f.focused == false

  test "I encode → decode keeps every field of each event":
    let events = @[
      InputEvent(kind: iekKey, keyAction: kaUp, key: "b", code: "KeyB",
                 keyModifiers: Modifiers(alt: true), repeat: true),
      InputEvent(kind: iekMouse, mouseAction: maDown, button: 2,
                 mouseX: 7, mouseY: 9,
                 mouseModifiers: Modifiers(ctrl: true, alt: true)),
      InputEvent(kind: iekScroll, scrollX: 1, scrollY: 2,
                 deltaX: 3, deltaY: 4,
                 scrollModifiers: Modifiers(shift: true)),
      InputEvent(kind: iekResize, width: 300, height: 200),
      InputEvent(kind: iekFocus, focused: false),
      InputEvent(kind: iekKeyboard, keyboardAction: kbaUp,
                 keyboardKey: "B", keyboardCode: "KeyB",
                 keyboardText: "x",
                 keyboardModifiers: Modifiers(shift: true, meta: true)),
    ]
    for ev in events:
      let dec = decodeInputEvent(encodeInputEvent(ev))
      check dec.kind == ev.kind
      case ev.kind
      of iekKey:
        check dec.keyAction == ev.keyAction
        check dec.key == ev.key
        check dec.code == ev.code
        check dec.keyModifiers == ev.keyModifiers
        check dec.repeat == ev.repeat
      of iekMouse:
        check dec.mouseAction == ev.mouseAction
        check dec.button == ev.button
        check dec.mouseX == ev.mouseX
        check dec.mouseY == ev.mouseY
        check dec.mouseModifiers == ev.mouseModifiers
      of iekScroll:
        check dec.scrollX == ev.scrollX
        check dec.scrollY == ev.scrollY
        check dec.deltaX == ev.deltaX
        check dec.deltaY == ev.deltaY
        check dec.scrollModifiers == ev.scrollModifiers
      of iekResize:
        check dec.width == ev.width
        check dec.height == ev.height
      of iekFocus:
        check dec.focused == ev.focused
      of iekKeyboard:
        check dec.keyboardAction == ev.keyboardAction
        check dec.keyboardKey == ev.keyboardKey
        check dec.keyboardCode == ev.keyboardCode
        check dec.keyboardText == ev.keyboardText
        check dec.keyboardModifiers == ev.keyboardModifiers
      else:
        discard

  test "BufferedInputSink records and logs each event":
    let sink = newBufferedInputSink()
    sink.submit InputEvent(kind: iekMouse, mouseAction: maClick,
                           button: 2, mouseX: 3, mouseY: 4)
    sink.submit InputEvent(kind: iekScroll, deltaX: 5, deltaY: -6)
    sink.submit InputEvent(kind: iekResize, width: 640, height: 480)
    sink.submit InputEvent(kind: iekFocus, focused: false)
    check sink.events.len == 4
    check sink.events[2].width == 640
    check sink.joinLog(" | ") ==
      "mouse click 2 3,4 | scroll 5,-6 | resize 640x480 | focus false"

  test "toAny / AnyInputSink forward events to the wrapped sink":
    let sink = newBufferedInputSink()
    let any = sink.toAny()
    any.submit InputEvent(kind: iekFocus, focused: true)
    check sink.events.len == 1
    check sink.events[0].kind == iekFocus
    var seen: seq[InputEventKind]
    let direct = newAnyInputSink(proc(event: InputEvent) {.gcsafe.} =
      {.cast(gcsafe).}: seen.add event.kind)
    direct.submit InputEvent(kind: iekResize, width: 1, height: 1)
    check seen == @[iekResize]
