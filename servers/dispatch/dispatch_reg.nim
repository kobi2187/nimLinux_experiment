# SPDX-License-Identifier: GPL-2.0
## How the launcher introduces a program to the dispatcher (K2b). Pure, shared by the kernel launcher
## (which writes these messages) and the dispatcher ELF (which reads them).
##
## The launcher holds one end of a REGISTRATION channel; the dispatcher holds the other (its bootstrap
## handle). When a program is started with the `dispatcher` grant (or `serve-<service>`), the launcher makes a
## fresh channel pair, writes one of these messages through the registration channel carrying one end of
## the pair, and gives the other end to the program. So the dispatcher learns who a peer is from the
## ONLY party that can say so, and a peer's identity is the handle its messages arrive on: nothing in a
## peer's own bytes names it.
##   client:  [9, allowedServices (bit i = ServiceKind i), ceiling (RequestClass)]   + the dispatcher's end
##   server:  [10, service]                                                         + the dispatcher's end

import mp_strict

type
  ServiceKind* = enum
    skFiles, skNet, skAudio, skRender

const
  TagRegClient* = 9'u64
  TagRegServer* = 10'u64
  RegMsgMax* = 16

proc encodeRegClient*(buf: var openArray[byte]; allowed: set[ServiceKind]; ceiling: range[0 .. 3]): int =
  ## Length of the message written into buf, or 0 if it did not fit.
  var bits = 0'u64
  for s in allowed: bits = bits or (1'u64 shl ord(s))
  var w = initWriter(buf)
  w.arrayHeader(3); w.putUint(TagRegClient); w.putUint(bits); w.putUint(uint64(ceiling))
  if w.ok: w.len else: 0

proc encodeRegServer*(buf: var openArray[byte]; service: ServiceKind): int =
  var w = initWriter(buf)
  w.arrayHeader(2); w.putUint(TagRegServer); w.putUint(uint64(ord(service)))
  if w.ok: w.len else: 0

type
  RegKind* = enum rkBad, rkClient, rkServer
  Registration* = object
    kind*: RegKind
    allowed*: set[ServiceKind]
    ceiling*: range[0 .. 3]
    service*: ServiceKind

proc decodeReg*(data: openArray[byte]): Registration =
  ## rkBad on any deviation.
  var r = initReader(data)
  let n = r.arrayAny()
  let tag = r.uintv(15)
  if tag == TagRegClient and n == 3:
    let bits = r.uintv((1'u64 shl (ord(high(ServiceKind)) + 1)) - 1)
    let ceil = r.uintv(3)
    if r.finished:
      result.kind = rkClient
      result.ceiling = int(ceil)
      for s in ServiceKind:
        if (bits and (1'u64 shl ord(s))) != 0: result.allowed.incl s
  elif tag == TagRegServer and n == 2:
    let s = r.uintv(uint64(ord(high(ServiceKind))))
    if r.finished:
      result.kind = rkServer
      result.service = ServiceKind(s)
