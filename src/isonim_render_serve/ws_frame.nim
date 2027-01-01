## ws_frame — the bridge's RFC 6455 frame codec.
##
## The codec is isonim-tui-serve's `wsframe`, re-exported here: one
## implementation for both servers, with its bounds (a frame payload over
## `MaxWsFramePayload`, or a 64-bit length with its most significant bit
## set, is refused with close code 1009; an undefined opcode or a reserved
## bit, with 1002; see `WsFrameDecoder.closeCode`).
##
## The bridge adds only the Close-frame payload it needs (RFC 6455 §5.5.1):
## a status code (RFC 6455 §7.4) followed by an optional reason, which
## `encodeWsCloseFrame` writes and `decodeCloseStatus` reads back.

import isonim_tui_serve/wsframe

export wsframe

proc encodeWsCloseFrame*(statusCode: uint16; reason: string = ""): string =
  ## An unmasked Close frame carrying the status code `statusCode`
  ## (big-endian) and then `reason`.
  var body = newString(2 + reason.len)
  body[0] = char(uint8((statusCode shr 8) and 0xFF))
  body[1] = char(uint8(statusCode and 0xFF))
  for i in 0 ..< reason.len:
    body[2 + i] = reason[i]
  encodeWsFrame(wsOpClose, body)

proc decodeCloseStatus*(payload: string): uint16 =
  ## The status code a Close frame's payload carries, or 0 when it has
  ## none.
  if payload.len < 2:
    return 0
  result = (uint16(uint8(payload[0])) shl 8) or uint16(uint8(payload[1]))
