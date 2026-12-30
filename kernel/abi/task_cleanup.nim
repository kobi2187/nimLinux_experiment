# SPDX-License-Identifier: GPL-2.0
## Task cleanup — release everything a task owns when it exits or is killed.
##
## Resources follow their owner: the app's region (and its user window), its
## handles, buffers and event subscriptions, and the display if it held it.

import ../../kernel/event_server
import ../../kernel/cap/capability as cap
import ../../mm/region_allocator
import ../../mm/user_window
import ../buffers/kbuffers
import ../display/display
import ../handles/khandles
import ../space/kspace

proc releaseTaskResources*(pid: uint32; regionSlot: int) =
  eventReleaseOwner(pid)
  khReleasePid(pid)                         # handles close; channels, in-flight handles released
  kbufReleasePid(pid)                       # buffers: lends return, handles close
  displayRelease(pid)                       # the display goes back to the console
  cap.capRevokeAllOf(pid)
  # The task's address space dies with it (back to the kernel's tables first if it is the loaded one).
  if regionSlot >= 0:
    ksDestroy(regionSlot)
    regionFree(RegionHandle(regionSlot))        # the slot is recycled at its last reference
