# SPDX-License-Identifier: GPL-2.0
## How much of every shared kernel table is in use, in one snapshot. A program that is gone must leave no trace
## here: `leaktest` (shell) compares snapshots around programs that exit, crash and are killed.
## A new shared table gets a value in `Resource`; the `case` below then refuses to compile until it is counted.

import ../process_table
import ../event_server
import ../cap/capability
import ../../mm/region_allocator
import ../../ipc/server_chan
import ../../ipc/handles/handle_table
import ../../ipc/handles/channel
import ../handles/khandles
import ../buffers/kbuffers

type
  Resource* = enum
    rsTasks = "tasks"
    rsRegions = "regions"
    rsObjects = "handle objects"
    rsHandles = "handles"
    rsChannels = "channels"
    rsBuffers = "buffers"
    rsBufFlights = "buffers in messages"
    rsArenaPages = "arena pages"
    rsCaps = "capability tokens"
    rsSubscriptions = "event subscriptions"
    rsServerChans = "named channels"

  Usage* = array[Resource, int]

proc usageOf(r: Resource): int =
  case r
  of rsTasks: int(procTable.taskCount)
  of rsRegions: regionUsedCount()
  of rsObjects: hsLiveObjects(gHs)
  of rsHandles:
    var n = 0
    for t in 0 ..< HsMaxTasks: n += hsHandleCount(gHs, t)
    n
  of rsChannels: chLiveChannels(gCh)
  of rsBuffers: kbufUsage().buffers
  of rsBufFlights: kbufUsage().inFlight
  of rsArenaPages: kbufUsage().usedPages
  of rsCaps: capLiveCount()
  of rsSubscriptions: eventLiveSubscriptions()
  of rsServerChans:
    var n = 0
    for ch in ownedChannels(): inc n
    n

proc usageNow*(): Usage =
  for r in Resource: result[r] = usageOf(r)
