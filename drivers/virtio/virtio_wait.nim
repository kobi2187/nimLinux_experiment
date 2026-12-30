# SPDX-License-Identifier: GPL-2.0
## How a polled virtio driver waits for its device. One place, because two drivers had the same bug: they gave up
## after a number of loop turns, which a busy host can use up in a few milliseconds.
## A driver that gives up MUST reset its device before it uses the queue or the request's memory again: the late
## answer would otherwise be taken for the answer to the next request, and written into memory now used for
## something else.

import virtqueue
import ../tsc

const
  RequestDeadlineNs* = 5_000_000_000'u64
    ## How long a request may take. Time, not loop turns: a busy host can stall a device for a second or two.
  SpinMaxIter = 5_000_000   ## the bound when the clock is not calibrated (tscReady() is false)

proc virtqueueWaitUsed*(vq: var Virtqueue): bool =
  ## Wait until the device has answered. False when the deadline passed (see the rule above).
  let timed = tscReady()
  let start = if timed: tscNanos() else: 0'u64
  var i = 0
  while vq.lastUsed == usedIdx(vq):
    inc i
    if timed:
      if tscNanos() - start > RequestDeadlineNs: return false
    elif i >= SpinMaxIter: return false
  true
