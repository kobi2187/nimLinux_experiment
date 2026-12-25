# SPDX-License-Identifier: GPL-2.0
## What the user approved, and how the file server hears about it (ROADMAP 14). Kernel glue between the store
## (servers/files/approvals.nim) and the file server's rules (servers/files/program_rules.nim).
##
## The store lives here only because the launcher and the shell still live in the kernel; it goes where they go. It is in
## memory: nothing is saved yet, and nobody asks the user yet. All calls come from the shell's task, with interrupts on.
##
## Every rule goes to the server as a message. Before a program runs, its rules are on their way, so they are there before its
## first request. If the server does not take a message for two seconds we HANG UP, and it stops: after a revoke there is
## either a server that knows it, or no server.
import ../../ipc/handles/handle_table
import ../../ipc/handles/channel
import ../../servers/files/[file_path, approvals, program_rules]
import ../handles/khandles
import ../process_table
import ../../arch/x86_64/cpu_primitives
import ../task_switch
import ../../drivers/pit
import ../../core/log
export approvals, file_path.Need, file_path.parsePath, file_path.FilePath

const TellTicks = 200'u64

var
  gApprovals: Approvals
  gRulesTo: Handle                     ## our end of the file server's rule channel; NoHandle = there is no file server
  gRunning: array[process_table.MaxTasks, tuple[who: uint32, program: ProgramFile]]
    ## the programs that may ask for files, by the launcher's number; 0 = free

proc faHangUp*(me: int) =
  ## The file server stops: it must not go on with rules that may be out of date.
  if gRulesTo != NoHandle: discard chClose(gHs, gCh, me, gRulesTo)       # ours, or already closed: gone either way
  gRulesTo = NoHandle

proc tell(me: int; msg: openArray[byte]) =
  doAssert msg.len > 0, "file access: a rule does not fit its message"
  let until = pitTicks() + TellTicks
  while gRulesTo != NoHandle:
    let r = chWrite(gHs, gCh, me, gRulesTo, msg)
    if r == crOk: return
    if r != crFull or pitTicks() >= until:
      if r != crPeerClosed: klog(llError, "file access: the file server does not take its rules; it is stopped")
      faHangUp(me)
    else:
      waitForTick()

proc tellFolder(me: int; who: uint32; folder: FilePath; allows: set[Need]) =
  var buf: array[RuleMsgBytes, byte]
  let n = encodeFolder(buf, who, folder, allows)
  tell(me, buf.toOpenArray(0, n - 1))

proc tellAll(me: int; who: uint32; program: ProgramFile) =
  let rules = gApprovals.rulesFor(program)
  for i in 0 ..< rules.n: tellFolder(me, who, rules.r[i].folder, rules.r[i].allows)

proc faProgramStarts*(me: int; who: uint32; name: cstring) =
  ## A program that may ask for files is about to run. `name` is the file it was loaded from.
  var path: array[MaxPathBytes, char]
  var n = 0
  if name[0] != '/':
    path[0] = '/'; n = 1
  var i = 0
  while name[i] != '\0' and n < path.len:
    path[n] = name[i]; inc n; inc i
  var program: ProgramFile
  if name[i] != '\0' or not parseProgram(path.toOpenArray(0, n - 1), program):
    klog(llWarn, "file access: this spelling of the program's file is not accepted, so it gets no folders"); return
  for g in gRunning.mitems:
    if g.who == 0:
      g = (who, program)
      tellAll(me, who, program)
      return
  klog(llError, "file access: more programs than tasks; this one gets no folders")

proc faProgramGone*(me: int; who: uint32) =
  for g in gRunning.mitems:
    if g.who == who and who != 0:
      reset g
      var buf: array[RuleMsgBytes, byte]
      let n = encodeGone(buf, who)
      tell(me, buf.toOpenArray(0, n - 1))

proc faServerStarts*(me: int): Handle =
  ## The end of a new rule channel for a file server that is about to run, or NoHandle: one is running already.
  if gRulesTo != NoHandle and not chPeerClosed(gHs, gCh, me, gRulesTo): return NoHandle
  faHangUp(me)
  if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 0, gRulesTo, result) != crOk:
    gRulesTo = NoHandle
    result = NoHandle

proc faServerRuns*(me: int) =
  ## It runs now and takes messages: everything that is approved for the programs that run.
  for g in gRunning:
    if g.who != 0: tellAll(me, g.who, g.program)
  var buf: array[RuleMsgBytes, byte]
  let n = encodeComplete(buf)
  tell(me, buf.toOpenArray(0, n - 1))

proc tellChange(me: int; program: ProgramFile; folder: FilePath) =
  ## What is approved for exactly this folder now, to every running copy of the program.
  var allows: set[Need]
  let rules = gApprovals.rulesFor(program)
  for i in 0 ..< rules.n:
    if same(rules.r[i].folder, folder): allows = rules.r[i].allows
  for g in gRunning:
    if g.who != 0 and same(g.program, program): tellFolder(me, g.who, folder, allows)

proc faApprove*(me: int; program: ProgramFile; folder: FilePath; need: Need): ApproveResult =
  ## The user said yes. A program that runs can use the folder at once.
  result = gApprovals.approve(program, folder, need)
  if result == apAdded: tellChange(me, program, folder)

proc faRevoke*(me: int; program: ProgramFile; folder: FilePath; need: Need): RevokeResult =
  ## The user takes it back, from programs that run too.
  result = gApprovals.revoke(program, folder, need)
  if result != rvNotThere: tellChange(me, program, folder)
