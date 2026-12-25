# NimixOS Architecture Decisions

## Binary Formats

### ELF vs WASM assignment
- **ELF servers** (`build/apps/*.elf`): trusted OS-level components — schedulers, drivers, IPC servers, fs_server. Run in kernel address space (SASOS) or with elevated caps (microkernel). Named by convention as `<name>_server.elf` or `<name>.elf`.
- **WASM apps** (`.wasm`): user applications — sandboxed, capability-gated. Can't touch kernel data structures directly. Named as `<name>.wasm`.
- **Rationale**: WASM gives us a real sandbox boundary without hardware rings. ELF servers are trusted and need direct kernel ABI access. Both formats coexist on the FAT disk image.

### IPC Message Format: MsgPack
- **Decision**: All IPC messages between kernel and userland, and between apps, use MsgPack encoding.
- **Rationale**:
  - Inspectable (self-describing, typed) — like BMessage in BeOS but without the proprietary envelope
  - Compact binary — no parsing overhead like JSON
  - Schema-free — sender and receiver evolve independently
  - Standard (IANA-registered, cross-language) — future Nim/C/WASM apps interop cleanly
- **Scope**: ServerChan messages, event pub/sub payloads, syscall arguments (when we have real syscalls), capability grant messages.
- **NOT for**: raw bulk data transfers (use shared region + capability token for those).
- **Library split**:
  - `--os:any` (kernel): `kernel/ipc/msgpack_chan.nim` — hand-rolled, no stdlib. msgpack4nim's `streams` module needs `osalloc` which isn't available here.
  - `--os:standalone` (PIE ELF apps): **`msgpack4nim` works** — `nimix_abi_stub.c` provides the missing libc stubs (`stderr`, `exit`, `strlen`, `fwrite`, `fflush`) that Nim's `raiseOutOfMem` path needs.
  - Host tests: `msgpack4nim` directly.
- **Rule**: prefer `msgpack4nim` in apps where it works. Use `kernel/ipc/msgpack_chan.nim` only in kernel-context code (`--os:any`).

### IPC Message Size
- **Decision**: Variable-length messages with a leading size field (uint32 LE, bytes of MsgPack payload following).
- **Rationale**: Fixed-size messages waste memory for small pings and can't carry rich structured data. A leading size field lets the receiver allocate exactly what's needed and allows zero-copy forwarding.
- **Wire format**: `[u32 size][msgpack payload...]`

### Args passing to PIE ELF apps
- **Decision**: Per-region-slot kernel array (`gRegionArgs[slot][256]` in `kernel/abi/app_args.nim`).
- **Rationale**: Shared global buffer would be a race condition with thousands of concurrent fibers. Each region slot is independent. Shell writes before calling `appMain`; kernel ABI reads via `nimixGetArgs`.
- **Constraint**: 256-byte arg string limit per app invocation. Sufficient for shell commands; not for large config (use IPC for that).

## Scheduler

### Three-class ring scheduler
- **Decision**: Realtime > Server > App, intrusive doubly-linked ring per class, flat `tasks[32]` array.
- **Rationale**: O(1) pick-next without heap allocation. BeOS-inspired class separation. Monotonic PIDs (never reused) prevent kill-wrong-task bugs.
- **File**: `kernel/process_table.nim`

### procTable.current during synchronous app exec
- **Decision**: Shell sets `procTable.current` to the app's procSlot before calling `appMain`, restores it after return.
- **Rationale**: Until real preemption + context switch lands, apps run synchronously on the shell's stack. This lets `abiGetArgs` correctly identify which slot's args to return.
- **Revisit**: Once task 6 (preemption) + task 7 (context switch) land, `procTable.current` will be set by the PIT ISR on every context switch and this manual set becomes unnecessary.

## Shell

### Shell built-ins vs ELF apps
- **Built-ins** (stay in shell.nim): `help`, `version`, `meminfo`, `clear`, `model`, `exec`, `run`, `load ping`, `load pingpong`.
- **ELF apps on disk**: `ps`, `kill`, `stats`, `ls` — loaded via `execApp("X.elf", args)`.
- **Rationale**: Built-ins need direct kernel struct access or are boot-critical (help/version). Command apps benefit from being updatable without recompiling the kernel.

## Build

### nim-apps on disk image
- All `build/apps/*.elf` are copied to the FAT disk image via `make disk-add-apps`.
- `ping_server.elf` is intentionally excluded from the disk (it's spawned at boot from kernel init, not loaded on demand by the shell).

## OS Interaction Model

### Core pattern: apps talk to servers via IPC
Everything in NimixOS follows the same shape:
- **Servers** are ELF processes (ring 3, trusted) that own a resource and expose it via a named ServerChan.
- **Apps** (WASM or ELF) send requests to servers over that channel and block until a reply arrives.
- **event_server** is the pub/sub backbone: servers publish events (e.g. "file changed", "key pressed"), apps subscribe and get woken when the event fires.

This is the same model as QNX (message-passing to named servers) and BeOS (BMessage to BLooper), but with MsgPack as the wire format and capability tokens gating who can talk to whom.

### Current demos
- **ping/pingpong**: WASM app → `chanSend("ping")` → ping_server echoes reply → WASM receives it. Proves the full stack: WASM loader + ServerChan IPC + event_server pub/sub wakeup.
- These are demos only — the pattern they prove is the production pattern for every future OS service.

### Future services follow the same shape
| Service | Channel name | Events published |
|---------|-------------|-----------------|
| fs_server | `"fs"` | `"fs.changed"` |
| input_server | `"input"` | `"key.down"`, `"mouse.move"` |
| app_server | `"app"` | `"window.focus"`, `"window.close"` |
| log_server | `"log"` | — (write-only) |
| net_server | `"net"` | `"net.packet"` |

### event_server role
- Pub/sub, not RPC. Fire-and-forget notifications.
- Apps subscribe with `nimixEventSubscribe(topic)` → get a token → poll with `nimixEventPoll(token, ...)`.
- Wakes sleeping apps without busy-waiting (once sleep/wakeAfter lands — task 10).
- Not a replacement for ServerChan: use chan for request/reply, events for async notifications.

## Boot

### ping_server loaded from disk
- **Decision**: `ping_server.elf` (and all future servers) should be loaded from disk at boot, not embedded in the kernel binary.
- **Rationale**: Servers should be independently updatable. Embedding wastes kernel image space and couples server version to kernel version.
- **Path**: Boot sequence reads known server ELFs from disk, loads via `elfLoadPie`, registers in process table. Requires disk to be mounted before server init — currently disk mount is non-fatal; needs to become required for server boot.

## Dispatcher Server — Userland QoS and Concurrency Engine

### Vision

NimixOS targets **high performance, high concurrency, predictable latency, and operational simplicity**. The mechanism is a userland **dispatcher server** that centralises all app-to-service request routing and enforces QoS policy without requiring kernel changes.

### Core design goals

| Goal | How achieved |
|------|-------------|
| High throughput | CPS continuations — millions of in-flight requests, zero thread overhead |
| Predictable latency | Priority queue with per-class latency budgets (media < 5ms, GUI < 16ms, background best-effort) |
| No starvation | Aging: requests that wait too long get their priority bumped automatically |
| Simplicity | Apps are thin — they send one IPC message and wait; all policy lives in the dispatcher |
| Kernel stays minimal | Kernel I/O is serialised through the dispatcher; apps never call kernel directly for I/O |

### Architecture

```
App (WASM/ELF)
  │  send IPC request (MsgPack control / FlatBuffers data)
  ▼
dispatcher_server  ◄── policy rules (configurable)
  │  priority queue: (class, deadline, arrival_time)
  │  CPS continuation per in-flight request
  ├─► fs_server      (disk I/O, serialised)
  ├─► net_server     (network I/O)
  ├─► media_server   (audio/video decode/playback)
  ├─► input_server   (key/mouse events)
  └─► event_server   (pub/sub wakeups — operates at lower level, not routed through dispatcher)
```

Apps never speak directly to `fs_server`, `net_server`, etc. They speak only to the dispatcher. The dispatcher owns the ordering.

### Relationship to existing components

- **ServerChan** — remains the transport. Dispatcher listens on `"dispatch"` channel.
- **event_server** — operates independently at a lower level. It handles async wakeups (key pressed, file changed). The dispatcher handles request/reply I/O. These are complementary, not competing.
- **capIpc tokens** — gate who can send to the dispatcher. Untrusted apps must hold a cap.
- **`chanCall`** — apps use this for synchronous request/reply through the dispatcher.
- **kernel `procTable` priority classes** — coarse hint only (Realtime > Server > App). Fine-grained QoS policy lives entirely in the dispatcher's priority queue.

### Internal concurrency: Nim CPS

The dispatcher uses **Nim CPS** (`nim-cps`) to handle thousands of concurrent requests without OS threads. Each request becomes a `Continuation` — a heap-allocated state machine. When a request suspends (waiting for disk, waiting for a reply), it yields its continuation back to the dispatcher's run loop, which picks the next highest-priority continuation.

```nim
proc handleRequest(req: Request) {.cps: Continuation.} =
  let priority = policy.classify(req)
  await priorityQueue.enqueue(req, priority)   # suspend; yield to run loop
  let result = await kernelCall(req.op)        # suspend while I/O in flight
  await reply(req.caller, result)              # suspend until sent
```

This gives goroutine-scale concurrency with deterministic scheduling — the dispatcher's run loop is the only "thread" and it never blocks.

### Wire format: two planes

- **Control plane** (requests, capability grants, service discovery): **MsgPack** — self-describing, inspectable on serial, schema-flexible. Used for all request/reply messages.
- **Data plane** (media frames, bulk network I/O, large file transfers): **FlatBuffers** — zero-copy, fixed schema, pointer arithmetic into buffer. No parse cost on the hot path.

This mirrors the real-world split (Protobuf control + FlatBuffers data in Google's media stack, QUIC control + raw UDP data in streaming).

### QoS priority classes

| Class | Examples | Latency budget | Kernel I/O budget |
|-------|---------|---------------|-----------------|
| Realtime | Audio output, media decode | < 5ms | Preempts all |
| Interactive | GUI paint, key input | < 16ms (one frame) | Preempts background |
| Normal | File open, network request | < 100ms | Fair share |
| Background | Downloads, indexing, logging | Best-effort | Remainder |

Starvation prevention: any request waiting > 500ms gets bumped one class higher until served.

### App-side API

Apps don't see IPC directly. They use a thin Nim library:

```nim
import nimixos/media
media.play("file:///music.ogg")   # builds MsgPack msg, sends to dispatcher, waits for ack

import nimixos/net
net.download("https://...", dest) # enqueues in dispatcher as Background class
```

Non-Nim apps (C, WASM) use a header-only library that builds the same MsgPack messages and sends them over the `"dispatch"` channel.

### Kernel role

The kernel becomes a **thin hardware abstraction**:
- Handles interrupts, context switching, memory mapping
- Exposes `nimixAllocRegion`, `nimixSleep`, `nimixYield`, `nimixChanSend/Recv`
- Does NOT make policy decisions about I/O ordering or scheduling priority
- Disk/network drivers are kernel modules, but they only execute when the dispatcher says so

This makes the kernel nearly single-threaded in its I/O handling — one request in flight per device at a time — which eliminates whole classes of race conditions and makes behaviour predictable and auditable.

### Files to be created

| File | Purpose |
|------|---------|
| `servers/dispatch/dispatch_logic.nim` | Pure dispatcher logic: priority queue, CPS run loop, policy engine |
| `servers/dispatch/dispatch_kmod.nim` | Kernel module variant (monolithic) |
| `servers/dispatch/dispatch_server_elf.nim` | PIE ELF server variant (micro/SASOS) |
| `kernel/ipc/flatbuffers.nim` | Minimal FlatBuffers builder/reader for data-plane messages |
| `apps/nim/nimixos/media.nim` | Thin app-side media API |
| `apps/nim/nimixos/net.nim` | Thin app-side network API |
| `apps/nim/nimixos/fs.nim` | Thin app-side filesystem API |

## Bulk Data Transfer — Zero-Copy Memory Regions

### Problem

Moving bulk data (media frames, file contents, network payloads) through IPC message buffers requires at minimum two copies: sender → channel buffer → receiver. At 60fps 4K video (≈960 MB/s) or sustained disk I/O this is unacceptable.

### Solution: Capability-scoped memory regions

The dispatcher routes a **capability token pointing to a shared region**, not the data itself. The control path (request/reply metadata) uses MsgPack messages. The data path uses direct pointer access — zero copies.

```
App:       send {op:"read", path:"...", offset, len}   ← MsgPack, tiny
Dispatcher: route to fs_server
fs_server: fill region slot with disk data
           mint capMemRead for app's PID
           send {token, base, len} reply              ← MsgPack, tiny
App:       cast[ptr array[N,byte]](base)[]             ← zero copy, direct
App:       capRevoke(token) when done
```

In SASOS this is trivially zero-copy — all processes share one virtual address space, so the pointer is immediately valid in the app. Microkernel mode will require a `grantRegion` ABI call to establish the mapping (deferred until real page tables land).

### Memory capability rights

Extending `CapRight` in `kernel/cap/capability.nim`:

```nim
type CapRight* = enum
  capIpc         # send/recv on named channels
  capFs          # file system access
  capNet         # network access
  capAdmin       # kill tasks, spawn servers
  capMemRead     # read-only view of a specific region slot
  capMemWrite    # read-write ownership of a region slot
  capMemGrant    # can mint child caps from this region (parent only)
```

### Ownership patterns

| Pattern | Who holds what | Use case |
|---------|---------------|----------|
| **Exclusive** | Server: `capMemWrite`. App: `capMemRead` minted by server. | Normal file read |
| **Shared read** | Server: `capMemWrite + capMemGrant`. N apps each get `capMemRead`. Same region base. | Shared library, read-only cache |
| **Transfer (move)** | Server mints `capMemWrite` for app, revokes its own. | App owns buffer for encode/decode |
| **Parent-child** | Parent: `capMemWrite + capMemGrant`. Child: `capMemRead` only — cannot re-grant. | Sandboxed media decoder |

### Lifetime: reference-counted regions

`capMemRead` tokens can outlive the original `capMemWrite` holder. The region slot has a **ref count** (like `Arc<T>`):
- `capGrantRegion` increments ref count
- `capRevoke` decrements ref count
- `regionFree` only executes when ref count reaches zero

This prevents dangling pointers while allowing the server to release its own ownership without abruptly invalidating active readers.

### App-side API

```nim
# nimixos/memregion.nim
proc regionOpen*(cap: CapToken): (pointer, int)  # returns (base, len)
proc regionClose*(cap: CapToken)                  # decrements ref count
```

Non-Nim apps use the C header `nimixos.h` which provides the same interface.

### faststreams integration (future)

`nim-faststreams` (github.com/status-im/nim-faststreams) provides a zero-copy streaming API (`peek`, `advance`, `readInto`) backed by our region allocator. Apps get a `seq`-like interface without any copying. This is the long-term app-facing abstraction for streaming media and network data.

### What the dispatcher does (and doesn't do) in the data path

- **Does**: routes the control message, brokers the cap mint, forwards the token reply
- **Does not**: touch the data at all — the data path is entirely app ↔ region ↔ server

The dispatcher is on the critical path only for control (microseconds). The data path bypasses it entirely.

### Kernel role

`regionAlloc/regionFree` stay as-is. New additions:
- `capGrantRegion(slot, targetPid, rights) → CapToken` — mint a scoped memory cap
- `regionAddRef(slot)` / `regionDecRef(slot) → bool` — ref count management, returns true when hits zero

## Driver Strategy

### Virtio — primary driver model (near-term)

- **Decision**: All drivers targeting QEMU use virtio — no real hardware drivers for now.
- **Why**: Virtio is spec-driven (not quirk-driven), async-friendly (virtqueue maps to coroutine wakeup), and covers everything needed: net, block, GPU, input, entropy, serial.
- **Scope**: virtio-net and virtio-gpu are the next two drivers. virtio-net unlocks the network stack; virtio-gpu unlocks framebuffer graphics.
- **Integration point**: each virtio device is a kernel module (monolithic) or a userspace driver server (microkernel), both speaking the same virtqueue ring buffer protocol.

### Rump Kernels — future real-hardware breadth

- **Decision**: Do not attempt rump kernel port yet. Revisit when `irqSubscribe` and DMA-to-userspace mapping exist.
- **Rationale**: The `rumpuser` hypercall layer is ~1000 lines of C but requires two primitives NimixOS doesn't have yet: (1) `irqSubscribe(vec, cap)` — kernel routes interrupt to a userspace coroutine; (2) DMA-safe region mapping to userspace. Building rump before these exist means building on scaffolding.
- **Architecture**: when it lands, rump runs as a **userspace driver server** (PIE ELF process in microkernel model), not in the kernel. Kernel stays small. The boundary is a ring buffer between rump's thread world and NimixOS's coroutine world.
- **Why rump over BSD compat shim**: rump's `rumpuser` interface is a clean 20-call hypercall boundary. A BSD compat shim would require writing 5–10k lines of glue from scratch with no clean integration point.
- **Why not yet**: prerequisites are `irqSubscribe` + userspace DMA mapping, both of which emerge naturally from the microkernel driver server story. Build those first; rump slots in afterward.

### Userspace Driver Servers — microkernel endgame

- **Decision**: In the microkernel model, drivers are PIE ELF coroutine servers that own their MMIO region via cap token. Kernel routes interrupts to them via `irqSubscribe`.
- **Missing primitive**: `irqSubscribe(irqVec: int, cap: CapToken)` — kernel registers a cap-gated wakeup: when IRQ fires, resume the cap holder's coroutine.
- **DMA**: For a hobby OS, trust the driver server (no IOMMU). QEMU exposes `virtio-iommu` for safe experimentation later.

## Graphics and Audio — Raylib + naylib

### Decision: Raylib as the graphics and audio foundation

NimixOS targets game-engine-quality graphics and audio. Raylib is the chosen library because:
- Clean C codebase with a well-defined platform abstraction layer (`rcore.c`)
- Software renderer path — no GPU driver required initially
- miniaudio built-in for audio — one dependency covers both
- naylib provides idiomatic Nim bindings on top, so app code stays clean
- Raylib's `PLATFORM_CUSTOM` mode lets us replace the entire OS interface with our own

### Porting strategy

Raylib is not linked against a host OS — we provide a custom platform backend:

```
naylib (Nim API)
  └─ raylib (C library, PLATFORM_CUSTOM build)
       ├─ display → virtio-gpu framebuffer (zero-copy blit to region)
       ├─ input   → input_server IPC (key/mouse events via MsgPack)
       └─ audio   → audio_server IPC (miniaudio CUSTOM backend)
```

No X11, no Wayland, no OpenGL required. Raylib's software rasterizer draws into a raw `uint32*` framebuffer that maps directly onto the virtio-gpu display region.

### How to make raylib fast on NimixOS

The design choices that make raylib *faster* on NimixOS than on a conventional OS:

| Mechanism | What we do | Why faster |
|-----------|-----------|------------|
| **Zero-copy framebuffer** | Raylib's render target IS the virtio-gpu DMA region — no memcpy to display | Eliminates one frame buffer copy on every present |
| **Dedicated realtime task** | Raylib's game loop runs as a `tcRealtime` task in the scheduler | PIT preempts other tasks to keep frame timing consistent |
| **Direct virtqueue kick** | Present = single `virtqueueKick()` call, no syscall overhead | No kernel mode switch on every frame |
| **Zero-copy audio** | miniaudio writes directly into a region cap, audio_server reads it | No copy on audio buffer handoff |
| **No compositor overhead** | Apps that own the full screen (games) bypass the window manager entirely, rendering directly to the framebuffer | Removes compositor blit + z-order compositing cost |
| **Cap-gated exclusive display** | A game app holds `capMemWrite` on the display region — no contention | No lock/unlock on every frame, no shared surface management |
| **Coroutine-friendly design** | Raylib's `BeginDrawing/EndDrawing` maps to yield points — game loop is a coroutine, not a spinning thread | Cooperative yield between frames, no wasted CPU during vsync wait |

### Dependency chain

```
Task 16: virtio-gpu framebuffer init
  └─ Task 46: raylib rcore platform backend (PLATFORM_CUSTOM → framebuffer blit)
       ├─ Task 47: raylib software renderer
       └─ Task 48: raylib input wiring (input_server → raylib key/mouse state)
            └─ Task 50: naylib integration + validation
Task 51: audio_server ELF
  └─ Task 49: miniaudio custom backend → audio_server IPC
       └─ Task 52: hello-raylib.elf demo (draw + sound = full stack proof)
```

### "Fits like a glove" — NimixOS primitives ARE the platform layer

The goal is zero impedance mismatch. Every raylib platform call maps directly to a NimixOS primitive with no translation shim:

| Raylib platform call | NimixOS primitive | Notes |
|---------------------|------------------|-------|
| `CORE.Window.currentFbo` framebuffer ptr | `regionAlloc()` region cap → virtio-gpu display region | render target = DMA buffer, no copy |
| `PollInputEvents()` | `nimixEventPoll("input")` → key/mouse structs | input_server publishes; raylib reads same structs |
| `SwapScreenBuffer()` | `virtqueueKick(displayQueue)` | one write to a port, nothing else |
| `InitAudioDevice()` | open `"audio"` ServerChan + `capGrantRegion` for audio buffer | miniaudio custom backend owns a region cap |
| `WaitTime(seconds)` | `nimixSleep(ticks)` | maps directly to scheduler sleep |
| `GetTime()` | `pitUptimeTicks() / 100.0` | PIT tick counter, no libc needed |
| `TraceLog()` | `klog()` / `"log"` ServerChan | kernel log in kernel context, log_server in app context |

This means: the `rcore_nimixos.c` platform backend has **no abstractions of its own** — it is just thin glue that names our primitives. If a NimixOS primitive changes, one line in the backend changes. No layers to keep in sync.

### naylib vs raw raylib C

App code uses naylib (the Nim bindings). The port work happens entirely in `rcore_nimixos.c` — naylib sits on top unchanged. Apps never touch C directly.

### Input event type reuse

Raylib's `KeyboardKey` and `MouseButton` enums will be adopted as NimixOS's canonical input event types (published by input_server). This means apps that use naylib get input events with no conversion — the type coming off the wire *is* the raylib enum. No `case` statement mapping one enum to another.

### Software renderer vs GPU

Initially: raylib software rasterizer → virtio-gpu as dumb framebuffer (no 3D acceleration needed).
Later: when virtio-gpu virgl (3D) lands, raylib switches to OpenGL ES 2 via virgl. Only the present path in `rcore_nimixos.c` changes — app code is untouched.

## Open Questions

- UNCONFIRMED: Exact boot sequence for disk-loaded servers — does the kernel wait for disk mount before spawning servers, or retry asynchronously?
- UNCONFIRMED: Does the dispatcher use IST (Interrupt Stack Table) entries for its realtime class, or is PIT-driven preemption sufficient?
- UNCONFIRMED: FlatBuffers schema ownership — defined per-server or in a shared `schemas/` directory?

## QEMU debug tooling — autopsy + scalpel + automation (2026-06-28)

**Why:** serial-log grepping (`timeout + tail + grep`) was failing us — truncated
captures, ANSI noise, overwritten logs, and total blindness to silent faults /
triple faults (a checked testMode kernel produced a 0-byte log; a disk boot looked
fine on serial while actually trapping #UD forever). Researched QEMU debugging best
practices (QEMU GDB-stub + QMP docs, OSDev) and built reusable tooling.

**Built:** `tests/qemu_debug.py` (no external deps — raw-socket QMP) + Makefile targets:
- `make debug-log [DISK=] [UNTIL=regex]` — AUTOPSY. Boots with
  `-d int,cpu_reset,guest_errors -no-reboot -no-shutdown`, captures the QEMU event
  log + a de-ANSI serial transcript, and prints a *deduplicated* fault summary:
  exceptions collapsed by (vector, RIP) with counts, naming the vector (#UD/#GP/#PF/
  #DF…) and flagging fault loops. Caps the event log at 8 MB and bails early on a
  fault loop (an infinite exception otherwise fills the disk). `debug-log-test` = same
  on the testMode kernel.
- `make debug-gdb [DISK=]` — SCALPEL. Boots paused with the GDB stub (`-s -S`, :1234)
  and writes a `.gdbinit` that loads kernel symbols, sets breakpoints (kernelMain,
  panic, virtioBlkRead, virtioBlkInitPci) and a `vq` helper to dump used.idx.
  `set architecture i386:x86-64` for the 64-bit kernel.
- `make debug-qmp [UNTIL=] [MONITOR="info registers"]` — AUTOMATION. Boots with a QMP
  socket, waits for a serial pattern, runs a human-monitor command, quits cleanly.

**Validated on a real bug its first run:** boot traps `#UD invalid-opcode RIP=0x101e`
(RAX=0x3701) in an infinite loop — invisible to the old serial method. DETERMINISTIC
(3/3 runs; reproduces on danger AND checked builds, with AND without disk). Fires right
after `vfs: registered driver lwext4` — i.e. in `mountDisk()`→`vfsMount()` (kernel/init/
main.nim:333). RIP=0x101e is just past `_start` (0x100018) in the boot-stub low-memory
region — NOT valid kernel code → almost certainly a **corrupted function pointer /
return address** jumping into the boot stub. NOTE: this is a SEPARATE bug from the V10
timeout — the V10 fix is correct and *unblocked reaching it* (mount path now executes
because the disk read completes instead of timing out). Next: `make debug-gdb`, break at
vfsMount/mountDisk, step to the bad indirect jump. Likely in the fatfs/vfs/metadata_db
mount path (note metadata_db's known kernel-only seq/string corruption — may be related).

**Principle going forward:** on any silent fault / hang / triple-fault, run
`make debug-log` FIRST (autopsy) before reading serial; use `debug-gdb` to step
through logic bugs.

## SMP — Single-CPU constraint (2026-06-26)

**Current state:** Single CPU only. Two places encode this assumption:
- `syscallScratchRsp` (`arch/x86_64/syscall_gate.nim`) — plain global, saves user RSP on syscall entry
- `globalTss` (`arch/x86_64/tss.nim`) — single TSS, rsp0 updated on every context switch

**When SMP arrives — what to do:**

1. Define a `CpuLocal` struct in `arch/x86_64/cpu_local.nim`:
   ```nim
   type CpuLocal* {.packed.} = object
     selfPtr*:     pointer   # points at itself (used by swapgs)
     kernelRsp*:   uint64    # kernel stack top for this CPU (= TSS.rsp0)
     scratchRsp*:  uint64    # replaces syscallScratchRsp
     cpuId*:       uint32
   ```
2. Allocate one `CpuLocal` per CPU at AP boot; set `MSR_GS_BASE` to its address on each CPU.
3. In `syscall_entry` (boot_asm.S): replace `mov %rsp, syscallScratchRsp(%rip)` / `mov globalTss+4(%rip), %rsp` with `swapgs` + GS-relative loads:
   ```asm
   swapgs
   mov  %rsp, %gs:16     # save user RSP into CpuLocal.scratchRsp
   mov  %gs:8,  %rsp     # load CpuLocal.kernelRsp
   swapgs                 # restore user GS before call
   ```
4. Replace `globalTss` array/struct with one TSS per CPU, embedded in or adjacent to `CpuLocal`. Scheduler updates `cpuLocal[cpuId].tss.rsp0` on each context switch.
5. `syscallTable` stays global — it is read-only after `syscallTableInit()` and safe to share across CPUs.
6. AP bringup sequence: BSP sends INIT+SIPI, AP runs a startup stub that sets GS base, loads its per-CPU GDT+TSS, enables interrupts, then enters the scheduler idle loop.

**Resolving signal:** When APIC + SIPI AP bringup is started (adds `arch/x86_64/apic.nim` + `smp_boot.S`).

## Test Infrastructure — architecture and migration plan (2026-06-26)

### Current state (phase 1 — baked-in)

`tests/kernel_tests/main.nim` is compiled directly into the kernel binary via
`when defined(testMode)`. `make test-structured` builds `build/kernel-test`
(monolithic + `-d:testMode`), boots it, and parses `TEST PASS/FAIL/DONE` lines
from serial via `qemu_harness.py --structured`.

**Why baked-in first:** zero infrastructure cost; works without disk; lets us
build and validate the test protocol before adding loader complexity.

### Phase 2 — disk-loaded separate binary (target: after boot-from-disk lands)

`kernel_tests.elf` becomes a standalone PIE ELF on the disk image, loaded in
testMode before the shell via `elfLoadPie` — same path as `fs_server.elf` and
`dispatch_server.elf`. The `when defined(testMode)` call site in `kernelMain`
changes from a direct proc call to a disk load + jump. Test code is unchanged.

**Why:** tests become independently updatable without recompiling the kernel.
This mirrors the driver registry pattern — tests attach at runtime like drivers
are probed at runtime.

### Phase 3 — all 3 kernel models

Each model needs scaffolding to expose the same testable surface:

| Test | Monolithic | Microkernel | SASOS |
|------|-----------|-------------|-------|
| regionAlloc/Free | direct | direct (kernel space) | direct |
| capGrant/Check | direct | direct | direct (SIP cap) |
| procSpawn/Kill | direct | direct | direct |
| ServerChan send/recv | direct | double-copy via staging buffer | cap-gated direct copy |
| Ring-3 syscall path | procSpawnRing3 → iretq | procSpawnRing3 → iretq | procSpawnRing3 → iretq (type-isolated) |

Microkernel and SASOS IPC have different internal mechanics but the same
observable ABI — the user_tests ELF (ring-3) already covers this because it
exercises only the syscall ABI, not internal structs. The kernel_tests ELF
may need model-specific `when IsMonolithic` / `when IsMicrokernel` branches
for the IPC tests, or a shared adapter that maps to each model's internal API.

**Scaffolding plan:** Define a `TestIpcAdapter` in `tests/kernel_tests/ipc_adapter.nim`
with procs `testChanCreate/Post/Recv` that dispatch to the right model's
implementation. Each model wires it in its init. Tests call the adapter — same
test code runs on all 3 models.

### Ring-3 user test ELF

`tests/user_tests/main.nim` — compiled as a PIE ELF with `--os:standalone`,
linked against `nimix_abi_stub.o`. Runs in ring 3 via `procSpawnRing3`.
Exercises the full syscall path: trampoline → `syscall` → `syscall_entry` asm
→ dispatch table → kernel proc → `sysretq` → ring 3.
Works identically on all 3 kernel models because it only touches the ABI.
Added to testMode boot sequence after kernel_tests completes.

**Resolving signal for phase 2:** boot-from-disk (Milestone 1, open question #1).
**Resolving signal for phase 3:** when microkernel and SASOS model parity is targeted.

## Virtio transport split — MMIO vs PCI; SPAWN virtio-pci driver (2026-06-27)

### Context
While verifying Task 1 (boot fs_server from disk), `make test-structured` was fixed
to attach `disk.img` via `-device virtio-blk-pci`. The existing `virtio_blk.nim`
then failed at `blkFindMmio` with "BAR0 not MMIO or missing". Root cause: the
driver is written for the **virtio-MMIO transport** (virtio spec §4.2 — flat BAR0
with `VirtioRegMagic`/`VirtioRegStatus` register window), but `virtio-blk-pci` is a
**virtio-PCI transport** device (spec §4.1) — no MMIO magic register; configuration
is discovered via PCI capabilities (CommonCfg/Notify/ISR/Device) spread across BARs.
The two transports are incompatible at the register-access layer.

### Decision
1. **Introduce a `VirtioTransport` vtable seam** (`drivers/virtio/virtio_transport.nim`).
   The block driver and `virtqueue.nim` become transport-agnostic and call through it.
2. **Extract** the existing MMIO path into `virtio_mmio.nim` implementing the vtable.
3. **Write a new** `virtio_pci.nim` implementing the modern (virtio-1.0) PCI transport
   via the capability walk. This is the spawned sub-project (its own VISION/BACKLOG/
   STATE/DECISIONS under `subprojects/virtio-pci/`); first task is a SURVEY for a
   mature minimal virtio-pci reference to adapt.
4. `virtio_blk.nim` keeps its **frozen public API** unchanged:
   `virtioBlkInit*(): bool`, `virtioBlkRead*/Write*(sector,buf): bool`, `gVirtioBlkReady*`.
   `virtioBlkInit` gains transport selection (try PCI-modern, fall back to MMIO).

### Rejected alternatives
- *Extend virtio_blk.nim in place* — would tangle two transports in one file, against
  the code-size/complexity rules; the user asked for a separate modern driver.
- *Standalone virtio_blk_pci.nim with no vtable* — duplicates read/write logic; the
  vtable lets virtio-net adopt the same seam later.
- *Attach the disk as virtio-mmio in QEMU to match the old driver* — works short-term
  but virtio-pci is what real and standard QEMU targets use; worth doing properly.

### Why SPAWN
The PCI cap-walk + BAR mapping + modern queue setup is a self-contained module behind
one clean interface (the vtable). It fits the SPAWN profile: large, self-contained,
reachable through a single frozen API. Parent (fs boot-from-disk) proceeds against the
stub until the sub-project satisfies the vtable.

### The frozen seam (VirtioTransport)
```nim
# drivers/virtio/virtio_transport.nim
type VirtioTransport* = object
  probe*:      proc(): bool {.nimcall.}              # discover device, map regs/BARs
  negotiate*:  proc(features: uint64): bool {.nimcall.}  # status handshake + FEATURES_OK
  queueSetup*: proc(idx: uint16; ringPhys: uint64): bool {.nimcall.}
  notify*:     proc(idx: uint16) {.nimcall.}         # kick a queue
  readConfig*: proc(off: uint32): uint32 {.nimcall.} # device-specific config space
  irqLine*:    proc(): uint8 {.nimcall.}
```
(Exact field set may tighten during the sub-project's first task; any change to this
struct is cross-cutting and logged in BOTH this file and the sub-project's DECISIONS.)

### Drift
Block driver moves from single-file MMIO to transport-vtable + two backends. See
ARCHITECTURE.md drift log 2026-06-27.

## TW#24 osenv stub — obsolete, no work needed (2026-06-27)

**Survey result:** The backlog assumed msgpack4nim fails under `--os:standalone`
because of a missing `getenv`/`os` import, requiring an `osenv.nim` stub. Reproduced
the actual compile in `apps/nim/` (its `nim.cfg` + `panicoverride`): msgpack4nim
**compiles cleanly AND a full `pack`/`unpack` round-trip of an object-with-string
links with no error** (exit 0, no `getenv`/`std/os` reference). The `MsgStream` path
msgpack4nim uses does not pull in `std/os`. **Decision:** close TW#24 as already
satisfied; do not add an unnecessary stub (would be dead code against the
stdlib-preference + complexity rules). If a future `streams`-backed path reintroduces
the dependency, revisit then.

## testMode ELF load is not interrupt-safe — cli/sti around the load (2026-06-27)

**Bug:** In testMode, after kernel_tests completed, the boot hung non-deterministically
while loading `user_tests.elf` (the hang point moved between runs — different ABI-patch
numbers each time: 7/10/3/11). Earlier mistaken as a serial-flush/timeout artifact;
log-growth sampling proved a real hang (output froze at a fixed point, 14s+ idle).

**Root cause:** The hang point being *non-deterministic* proved it was asynchronous —
an interrupt (PIT at 100Hz, or another IRQ) firing during `launchElfBytes`
(ELF segment copy + relocation + ABI-stub patching + ring-3 `procSpawnRing3`). That
path is not interrupt-safe; a handler firing mid-load hangs the system. Confirmed by
wrapping the load in `cli()`/`sti()`: 3/3 runs then deterministically patch all 20
stubs and reach "App spawned in ring 3".

**Fix:** `cli()` / `sti()` around `launchElfBytes` in `runTestMode`
(`kernel/init/main.nim`). Scoped to testMode; the normal boot loads servers before
`enableInterrupts()` so it wasn't exposed. **Broader implication:** the loader/spawn
path should be made re-entrant or run under a lock before it's used with interrupts
live in production (e.g. shell `execApp`). Logged as a known sharp edge.

**Residual (separate task):** even with the load fixed, the spawned ring-3 app does not
execute its tests (no `suite=user_tests` output) — a scheduling/yield issue in the
testMode two-phase boot, tracked separately. Task 3's ring-3 mapAnon verification waits
on that.

## VFS and Metadata B+ Tree (2026-06-27)

### Context
To support files larger than 4GB (the FAT limit) and support flexible metadata tagging (like BeOS BFS attributes), we need a better filesystem block layer (such as LittleFS and/or LwExt4) and a tag-query database. We want the tag database to be pure Nim.

### Decision
1. **Virtual File System (VFS) Layer:**
   Introduce a unified, prefix-routed VFS interface in `fs/vfs.nim`. 
   FileSystem drivers (FatFs, littlefs, lwext4) register themselves with a path prefix (e.g. `/fat/`, `/lfs/`, `/ext/`). The kernel-side ABI delegates all filesystem reads, writes, and directory listings through the VFS prefix router, falling back to the primary `/fat/` volume if no prefix matches.
2. **Metadata B+ Tree Database:**
   Implement a pure Nim on-disk page-structured B+ Tree in `fs/metadata_db.nim` to index schema-less metadata tags.
   - The index is stored as a file `/metadata.db` on any underlying filesystem.
   - The tree keys are formatted as `key:value:fileId` to allow $O(\log N)$ range-based prefix queries (e.g. searching for all files with tag `artist:Daft Punk`).
   - The file contents (blobs) are stored on the underlying block filesystem (littlefs or lwext4) named by their unique file IDs.
3. **Decoupled Architecture:**
   The database runs entirely on top of the VFS block-filesystem abstraction, making it database-independent of the underlying storage format.


## CPS actor idiom — suspend/plant/resume; {.cursor.} self-ref (2026-07-03)

### Context
12 POC iterations (see `experiments/actor_poc/`, memory
`reference_cps_mechanics.md`) tried a looping actor that pops its own mailbox
inside the cpsMagic. All variants hit stale re-processing or one-behind
delivery. Root cause: iterator (yield-out) and actor (handle-in) are duals —
a break-point placed for "pause when value ready" stops BEFORE the handler
leg for handle-in, so the handler either never ran or re-ran stale state.

### Decision
`runtime/actor.nim` uses the idiom from nim-works/cps `examples/coroutine.nim`:
- `suspend()` cpsMagic is a dumb park — stores `a.suspended = a`, reads nothing.
- Sender plants the message into `a.pending` BEFORE `resume()`.
- Body reads via `recv()` (cpsVoodoo) AFTER suspend returns — always fresh.
- Body shape: `while true: suspend(); handle(recv())`.

Message consumption moved from the magic into the body removes the duality
mismatch entirely. Verified: `tests/test_actor.nim` — 4 sequential deliveries,
correct order, no duplication, no loss.

### {.cursor.} on the self-reference
`suspended* {.cursor.}: Actor` — plain field made an uncollectable ARC ref
cycle (`CycleCreated` warning; every parked actor leaked). `{.cursor.}` marks
it a non-owning view: safe because it points at the continuation itself and
`deliver` nils it before resume — lifetime strictly contained. Warning gone,
test still green.

### Constraint
nim-cps requires `--mm:arc --panics:on` — incompatible with the host-test
default `--mm:refc` (`make test`). Actor test runs standalone:
```
nim c --skipParentCfg --os:linux --mm:arc --panics:on --path:. \
  --nimcache:.nimcache_actor -r tests/test_actor.nim
```
(Same class as `make test-arc` dispatcher tests.)

### Rejected alternatives
- Looping actor with internal mailbox pop in the magic (POCs 1–11) — the
  duality bug above.
- ORC instead of {.cursor.} — nim-cps targets arc; cycle collector unnecessary
  for a lifetime-contained self-view.

## Dispatcher Stage 1 — single actor run loop; peek-then-pop backpressure (2026-07-03)

### Context
`dispatch_logic.nim`'s two CPS loops (`ingestRequests`/`dispatchRequests`)
had no suspend point — under a trampoline they spin forever; they also had
zero callers. The actor primitive (DECISIONS §CPS actor idiom) provides the
missing park/wake surface.

### Decision
ONE long-lived dispatcher actor replaces both loops:
- body: `while true: suspend(); case kind: request → ingest | tick →
  dispatchTick; drain()`
- transport delivers `MailMsg` events: `mkRequestMsg(wire)` / `mkTickMsg()`
- `drain` forwards queued requests in priority order, **peek-then-pop**: a
  request is popped only after its send succeeds. Backpressured requests
  stay queued with their original `arrivalTick`, so QoS aging keeps running
  while they wait. (First drafted pop-then-requeue — rejected: requeue
  restamps arrival, resetting the aging clock; caught by test_actor_tick_aging.)
- send failure (`iface.send < 0`) = backpressure signal; retry on next wake.
`priority_queue.nim` / `qos_policy.nim` unchanged.

### Benchmark (make bench-arc, release)
Full pipeline (deliver → msgpack decode → classify → pqPush → drain: peek,
encode, send, pop → re-park): **~377 ns/request ≈ 2.7M req/s single-threaded**.
Actor machinery ~60 ns; MsgPack encode+decode ~310 ns. Realtime QoS budget
(5ms) is ~13,000× the pipeline cost — design carries the performance; no
micro-tuning warranted.

### Stage 2 (deferred)
Per-request continuations with reply correlation (DECISIONS' `handleRequest`
sketch) when request/reply + cap-gating land (Milestone 2). Bench says
affordable: 328 B + ~60 ns per in-flight request.

### Rejected alternatives
- Two actors (ingest + route): route has nothing to park on while sends are
  fire-and-forget — a seam with no payoff.
- Pop-then-requeue drain: resets aging clock (above).

## V10b — virtio-pci CommonCfg needs volatile access; root cause of blk timeouts (2026-10-25)

### Context
Every virtio-blk(pci) request timed out (`used.idx` never advanced), so `mount`,
`ls`, `exec` — the whole disk path — were dead. The V10 "uncached DMA ring" fix
had not cured it; the author's own `qemu_test.log` also stops at the first sector
read.

### Evidence (QEMU 8.2, TCG)
- `-trace virtio_*`: status reaches 15 (DRIVER_OK) and QEMU *receives* both
  notifies, but never pops a buffer.
- HMP `info virtio-queue-status`: device holds `desc=0x19d8000` (correct) but
  **`avail=0, used=0`**. QEMU latches all three ring addresses on the
  `queue_enable=1` write.
- `objdump` of `commonQueueSetup`: GCC emitted select → descLo → **enable** →
  descHi → avail (merged 64-bit) → used. Plain stores through `ptr` to a struct
  are reorderable/mergeable/eliminable; an uncached mapping only stops CPU
  caching, not the compiler. `writeGuestFeatures`' first `select=0` is likewise a
  dead store the compiler may drop.

### Decision (SURVEY: adopt `std/volatile`, the Nim analogue of Linux readl/writel)
- `cfgGet`/`cfgSet` templates in `virtio_pci.nim`; every CommonCfg access in
  virtio_pci, the PCI transport, gpu, net, snd, input goes through them.
- `notifyWrite` = compiler barrier + volatile 16-bit store (Linux virtio_wmb +
  iowrite16); `isrRead` volatile (a discarded plain load is deleted outright, yet
  the read is what acks the IRQ); `deviceConfigRead32` volatile.
- `commonKick` selects the queue before reading `queue_notify_off` — that field
  reads back for the *selected* queue and QEMU derives the kicked queue from the
  doorbell address, so the old code could kick the wrong queue (net RX after TX
  setup). Latent; fixed in the same pass.

### Result
`mount` → "FAT volume mounted"; ELFs load from disk. QEMU harness 4/11 → 5/11
(remaining failures cascade from the pre-existing post-ring-3-spawn hang, TW#65).

### Rejected
- `asm volatile("" ::: "memory")` between every store — works, but one forgotten
  barrier silently reintroduces the bug; per-access volatile is local and auditable.
- Marking the `common` pointer target `{.volatile.}` — Nim applies it to the
  variable, not pointee fields.

## Dispatcher transport pump + strict untrusted decode (2026-10-25)

### Decision
- `dispatchPump(ds, actor)` in `dispatch_logic.nim`: one quantum = drain up to
  `PumpMaxPerQuantum` (64) messages from `iface.recv("dispatch")` into the actor,
  then deliver one tick. Transport-neutral — kmod and ELF variants share it. A
  recv that fills the buffer may be truncated (`abiChanRecv` copies min) → dropped.
- `tryDecodeRequest` in `dispatch_wire.nim`: strict hand decoder for
  `[uint, uint]`. msgpack4nim validates shape with `assert` → AssertionDefect →
  fatal under `--panics:on`, so one malformed app message killed the dispatcher
  (caught by a new test). `decodeRequest` kept for trusted callers.
- ELF variant builds with `--os:any --panics:on` (CPS on): nim-cps references
  `getCurrentException`, which system.nim omits for `hostOS == "standalone"`.
  Four libc no-ops added to `nimix_abi_stub.c` (ferror, clearerr, strerror,
  __errno_location) for syncio error paths — same pattern as the existing
  fwrite/fflush stubs. Verified: links with only `_start` unresolved (like every
  app), RELATIVE relocs only, loads + spawns in ring 3 in QEMU.

### Not done — cross-cutting, needs dialogue
- No `"dispatch"` ServerChan is ever registered and the ABI has no way for an ELF
  to register one: the ELF dispatcher receives nothing until a `chanCreate` ABI
  call (or kernel-side pre-registration) exists.
- kmod variant: running CPS in the kernel needs `--panics:on` on the kernel build
  and a boot hook; deferred.

## Capability table valid when zero-initialised (2026-10-25)
`capTableInit` is never called by the kernel, so `nextSerial` started at 0 and the
first grant minted `makeToken(0, 0) == NullCap` (in-kernel tests
`cap_grant_not_null`/`cap_check_right` failed). `capGrant` now skips serial 0
*before* minting, making the zero value valid without an init call. Regression
test `testGrantOnZeroInitTable` (fails before, passes after). Structured suite 24/24.

## Build portability + stale-kernel trap (2026-10-25)
- Hardcoded `/home/kl/prog/...` paths in `fs/fatfs.nim`, `runtime/wasm_*.nim`
  replaced with `{.compile.}` paths relative to the module and `currentSourcePath`
  -derived `-I` flags; Makefile `NIM ?= nim`; nimble path in `TEST_FLAGS`.
- `build/kernel-%` and `build/kernel-test` listed no prerequisites, so edits never
  rebuilt them (`make iso` booted a stale kernel; `make test-structured` ran an old
  one). Both now depend on `FORCE`; nim's own cache keeps rebuilds fast.
- `kernel/init/main.nim` testMode branch lost its `process_table`/`pit` imports in
  the c6d7425 refactor and no longer compiled; restored.

## Review of ccfeb6d modules (2026-10-25)
`ipc/mpsc_ring.nim` (Vyukov bounded MPSC), `arch/common/bit_intrinsics.nim`,
`fs/littlefs_wearleveling.nim` landed with no callers and no ADR. Tests pass and
are now wired into `make test` / `make test-arc`. Flags for the human:
- `mpsc_ring` duplicates `ipc/mailbox.nim`'s role; it is the natural SMP backend
  for Mailbox behind Mailbox's unchanged interface — swap when SMP (open question
  #5) starts, not before (single-CPU cost with no benefit today).
- `littlefs_wearleveling` is a 16 KB in-RAM toy FS registered at `/lfs_wl/`, not
  littlefs. It conflicts with §VFS (vendor real littlefs/lwext4) and had no SURVEY.
  Keep as a VFS test double or delete — human's call.

## Decision principles from the human (2026-10-26)
"Decisions should match the general vision: microkernel, functionality in
servers, actors and lightweight fibers, capabilities, and libraries for an
oskit, modular and encapsulated. Not a POSIX OS-threads type of operating
system. Some prerequisites are allowed to enable the basis." Recorded in
VISION.md as design axioms; the four open calls of 2026-10-25 resolved by it:

| Call | Resolution | Rejected |
|------|-----------|----------|
| Who creates the dispatch channel | Server creates it: `chanCreate(name)` → receive capability; `capRecv(tok)`; plain `chanRecv` refused on owned channels | Kernel pre-registration (policy in kernel); pid-based receive check (ambient authority) |
| `--panics:on` in kernel for dispatch_kmod | PARKED. Dispatcher is a userspace server; no CPS runtime in the kernel | Changing kernel flags for a kmod variant the microkernel path doesn't need |
| littlefs_wearleveling | Renamed `ramfs` (honest oskit VFS lib / test double); real littlefs after Nim-ecosystem survey | Delete (loses a useful test double); keep misleading name |
| mpsc_ring | PARKED as Mailbox's SMP backend; fibers are single-CPU today | Adopting now (cost, no benefit, OS-thread test harness only) |

## Ring-3 bring-up — eleven root causes (2026-10-26)
Method: QEMU `-d int`, HMP, gdb backtraces, objdump — every fix has evidence.
TW#72 "RIP=0x101e" was REAL, not stale. In discovery order:
1. **Trampoline** 12 B, no `ret`/`mov r10,rcx` → ran stub leftovers after
   sysret. → 16 B complete function; loader refuses stubs < 16 B.
2. **Patch table** hand list 20/28 → single `NimixSyscallSymbol` table +
   test cross-checking `nimix_abi_stub.c`.
3. **syscall_entry** arg shuffle swapped a2/a3.
4. **First switch** to a ring-3 task `ret` to 0 → kstack starts with
   `isr_restore`.
5. **User RW/X**: boot map has no User bit → `mm/user_window` grants the
   app's own region at spawn, revokes at exit. Interim: one shared address
   space; per-app CR3 remains the real isolation step (OPEN, see VISION).
6. **TLS**: Nim threads:on → `%fs` loads, FS=0 → apps `--threads:off`
   (matches "no OS threads").
7. **Shell not a task** (current=-1) → `procAdoptCurrent`; exit/sleep/yield
   block with `sti;hlt` (`waitForTick`) so the PIT does the real switch.
   Interim until Phase E block-on-mailbox/wake-on-deliver.
8. **fxsave** buffer unaligned (#GP) → `{.align(16).}`.
9. **Kernel stack overflow**: 4 KB kstack, `abiProcList` copied a whole Task
   (>4 KB frame) into procTable → 16 KB stacks, in-place `claimSlot`, ptr
   reads, canary checked every tick.
10. **GDT order**: SYSRETQ needs user data before user code; got CS=0x2B
    (TSS) → #GP(0x28) on the next ring-3 IRQ. Standard layout (DS 0x1B,
    CS 0x23, STAR[63:48]=KernelDS). Shared `syscallScratchRsp` → user RSP
    now on the task's own kstack.
11. **Heap**: apps never ran `NimMain` (`--noMain`) → `nimixAppInit()`;
    Nim's standalone heap is `array[float64]` → 8-aligned in EVERY binary,
    so `p & ~PageMask` found wrong chunk headers (also the likely root of the
    kernel "seq/string corruption" sharp edge). SURVEY: adopt Nim's own
    `-d:nimAllocPagesViaMalloc` for apps (page-aligned arena malloc);
    kernel keeps its malloc (wasm3 needs it; it logs via Nim strings so it
    can't back Nim's allocator) and page-aligns `theHeap` via
    `-fdata-sections` + kernel.ld. `tests/check_heap_alignment.sh` runs in
    `make build`/`nim-apps`. Rejected: patching stdlib; linker trick for apps.
Also: allocRegion gave apps kernel heap in mono/micro → all models allocate
from the app's region; nim-cps tracing off for the dispatcher ELF (4096-entry
trace deque per continuation in debug builds).

### Result
Structured 41/41 (user_tests 17/17 — first ring-3 suite run); harness 10/11;
dispatcher + apps concurrent, zero faults. Known open: `ls` → fsReadDir("/")
fails (FS layer); kernel string compare failed before the heap fix — kernel
strings should be re-verified (metadata_db sharp edge).

## Apps are WASM, system + servers are ELF; everything works end to end (2026-10-26)
Human: "Regular apps are wasm, servers and system are elf." Implemented:

- **Shell** resolves a bare name on disk: `name`, `name.elf`, `name.wasm`;
  launches by magic (`\x7fELF` / `\0asm`), passes args to both. The hard-coded
  ls/ps/stats/kill commands are gone (they are just ELF tools now).
- **Nim → WASM app SDK** (`apps/wasm/`): `--cpu:wasm32` via clang +
  wasm32-wasi *headers only* (apt wasi-libc); `nimix_wasm_rt.c` supplies the
  libc corner Nim needs, so a module imports ONLY `env.*` NimixOS calls —
  enforced by `tests/test_wasm_apps.py`. Same entry rules as ELF apps
  (NimMain first; page-aligned arena via nimAllocPagesViaMalloc; 1 MB — Nim's
  first page request is ~516 KB). SURVEY: rejected linking WASI libc (would
  import wasi_snapshot_preview1 — ambient OS authority the sandbox must not
  have) and writing apps in C (keeps the OS one language).
- **Client/server pattern for WASM apps** (already used by pingpong): send to
  a server channel (needs CapIpc), reply as an event on a client topic.
  fs_server protocol: `"<topic>\0<path>\0"` → event: int32 status + ≤508 B.
  Larger reads → zero-copy region caps once WASM can map regions (seam).
- **Servers own channels** (`chanCreate`/`capRecv`) and yield when idle.
- **Ownership-scoped cleanup** (`kernel/abi/task_cleanup.nim`): exit AND kill
  release region + user window, owned channels + their capabilities, and event
  subscriptions; WASM modules release their subscriptions when they end. Fixes:
  killed server could never restart; subscriptions leaked (256-run limit).
- **Every model works**: procTableInit was monolithic-only → micro/sasos
  booted with a corrupt scheduler table and kernelMain silently returned.
- **Kernel `--panics:on`** + `rtl_stubs` stderr → serial: a failed check now
  prints and halts instead of unwinding silently out of kernelMain (that is
  how the microkernel failure hid). Overrides the 2026-10-26 "PARKED" note for
  a different reason: fatal-and-visible kernel defects, not CPS.
- VFS drivers registered at boot (FatFs default `/`, ramfs `/ram/`) — `ls`.
- wasm3 runtime/env freed per run (leaked every launch), 64 KB value stack.
- Per-request virtio TRACE output gated behind `-d:virtioTrace`.

Verified: host + ARC + WASM host tests; structured 41/41; QEMU harness
16/16 on microkernel, SASOS and monolithic; kill/restart/duplicate scenarios.

## QEMU integration, virtio drivers verified on the host, debug tooling (2026-10-26)

Request: improve QEMU integration and the virtio drivers; enable valgrind and
debugging tools over serial and natively.

**One QEMU launcher** — `tools/nimix_qemu.py` (library + CLI) is now the only
place that builds a QEMU command line: device set (`blk net gpu snd input |
all`), display, accel (KVM when available), serial, gdb stub, QMP (unix
socket client with `screendump`/`send_key`/`hmp`), event log, pcap, wav.
`tests/qemu_harness.py`, `tests/qemu_debug.py`, `tests/qemu_devices.py` and
the Makefile `qemu*` targets all use it (four duplicated command lines and a
second QMP client removed). SURVEY: rejected the `qemu.qmp` PyPI package (an
extra dependency for ~40 lines) and libvirt (far heavier than the need).

**Devices are verified by their effect on the host, not the guest's word**
(`make test-devices`, `shell/devtest.nim`): gpu → screendump pixels of four
colour bars; snd → wav recording at ~440 Hz; net → our UDP marker in a pcap;
input → keys injected via QMP arrive as evdev codes through the IRQ path.
Writing that test exposed six real driver bugs, all fixed:
1. **virtio-gpu showed nothing**: `gpuSubmitCmd` spun on a non-volatile
   `used.idx` (hoisted load → "done" before the device answered); responses
   were never checked. Now acquire-load + per-command OK_NODATA check, and the
   framebuffer has its own DMA allocation (it overran the 3 ring pages by 4 MB).
2. **virtio-snd**: wrong request codes/enums, event+tx sharing a ring, non-spec
   tx chains → rewritten to spec 5.14 (3-descriptor xfer/data/status chains).
3. **Queue size mismatch (all virtio-pci devices)**: drivers assumed 256-entry
   rings but never wrote `queue_size`; snd/input default to 64, so ring indices
   diverged after 64 entries (QEMU: "Desc next is 64" → device broken).
   `QueueSize = 64` for every queue and the driver states it
   (`pciQueueAttach` → `commonQueueSetup(..., ringSize)`, additive API — see
   subprojects/virtio-pci DECISIONS). Rejected per-queue sizes for now: the
   ring arrays are typed by the constant; revisit if a queue needs depth.
4. **Shared INTx lines**: the slave PIC cascade (IRQ2) was never unmasked, the
   lines were edge-triggered, and polled devices (blk/gpu/snd) raised the
   shared line with nobody acknowledging it — after blk's first interrupt line
   11 stayed high and net/input never interrupted again. Now: per-line fan-out
   dispatcher (`wirePciIrq`), ELCR level-triggered PCI lines, IRQ2 unmasked,
   polled drivers set PCI Command.InterruptDisable, IRQ drivers read their ISR.
5. **snd completions**: QEMU 8.2 fills tx used entries without publishing
   used.idx; completion is taken from the per-request status the device writes
   (spec-valid), and `virtioSndFinish` cycles STOP/RELEASE/PREPARE/START to
   hand back the last held period. Sounds are padded to whole periods.
6. Init order: virtio before modules/filesystems (FAT mounts at boot).

**Debugging over serial**: every CPU exception (except #DB/NMI/#BP) prints a
crash report — vector, error code, CR2/CR3, all registers, frame-pointer
backtrace — and halts (previously only 4 vectors had handlers and they
*returned*, re-faulting forever). Nim runtime panics (`rtl_stubs.c exit/abort`)
print a backtrace too. The kernel builds `-fno-omit-frame-pointer`.
`tools/symbolize.py` names frames from the ELF (`nm`; `addr2line` lines with
`make DEBUG=1`), apps via the logged PIE load bias. `dmesg` shows a 16 KB
klog ring (`core/klog_ring.nim`). `devtest crash-pf|crash-ud|crash-panic`
exercise the whole path in `make test-devices`.

**Debugging natively**: `make test-valgrind` (memcheck, `-d:useMalloc`) and
`make test-asan` (ASan + UBSan) run every host test; the host-test list is
now one Makefile variable shared by `test`/`test-valgrind`/`test-asan`.
UBSan's first run found a real defect: the per-task kernel stack started
4 bytes past an 8-byte boundary (misaligned canary, misaligned stack base) →
`kstack {.align(16).}`. `make qemu-debug` + `make gdb-attach` load
`tools/gdb/nimix.gdb` (nimix-bt frame-pointer backtrace without debug info,
nimix-dmesg, nimix-sym, nimix-app for PIE apps, nimix-breaks).

Verified: `make test`, `test-arc`, `test-valgrind`, `test-asan` clean;
`test-devices` 7/7; `test-structured` 41/41; `test-qemu-models` 16/16 × 3.

## User-mode faults kill the task, not the machine (2026-10-26)

Human asked whether crashes halting the system follow from the joined address
space and the absence of OS threads. They do not. A ring-3 fault traps into
ring 0 on the task's own kernel stack with `cs & 3 == 3`; the kernel's state
is untouched, so the task can be ended exactly like `exit` (release region,
channels, caps, subscriptions; `procKill`; never resume it) whatever the
concurrency model. The shared address space weakens *isolation* (per-app CR3,
VISION open question 6), not *recovery*: only the running app's region is
user-accessible, so a stray user access faults instead of corrupting others.
Kernel-mode faults still halt — shared kernel state may be corrupt, and the
SASOS model's type-safe "apps" run in ring 0, so that is the honest policy.
WASM apps never reach this path (wasm3 traps are soft errors).

Mechanism: `kern/interrupts` exposes `userFaultKill` / `userStackBounds`
hooks (no dependency on the process table); `initSyscallGate` — where ring 3
becomes possible — installs `abiKillFaultingTask` / `abiCurrentTaskBounds`.
The user backtrace only follows frames inside the task's own region, so a
corrupt user rbp cannot make the kernel fault while reporting. Rejected:
installing the hooks from `wireSharedAbi` (drags the IDT asm into host tests
that import a model).

Found on the way: **`ExceptionContext` declared the 15 GPRs in reverse** of
`isr_common_stub`'s push order, so every register read from a trap frame was
another register (ctx.rbp was r9; kernel backtraces only worked by luck).
Fixed and pinned with compile-time `offsetOf` checks. Ring-3 spawn and the
sched/* copies were order-independent, so nothing else moved.
Apps now build with frame pointers; `fault.elf` (system tool) faults on
purpose; the Makefile's per-tool rules became one pattern rule (`NIM_TOOLS`).

Verified: `make test-devices` 10/10 (two user faults in one boot, shell alive,
region reused, frames symbolized to nullWrite/invalidOpcode via --app).

## Roadmap B, step 1: rasterizer, bitmap font, VT terminal, framebuffer console (2026-10-27)

**Boundary (reversible, logged for the human):** the drawing and terminal
code are *libraries* with no kernel imports — `gfx/` (canvas, UTF-8, bitmap
font), `term/` (VT model, incremental renderer), `input/` (evdev keymap) —
host-tested and usable unchanged by a userspace app_server / terminal app.
Their first consumer is a kernel **framebuffer console** (`kernel/console/`),
the fbcon equivalent: a basis prerequisite (see the principles: "some
prerequisites are allowed to enable the basis"), not GUI policy. The GUI
terminal *app* in a window comes with app_server (roadmap C) and reuses the
same libs; the kernel console can then become the fallback/boot console.

SURVEY:
- Font — adopted **Spleen 8x16** (BSD-2, Frederic Cambus; vendored BDF +
  licence; `tools/bdf2nim.py` → `gfx/font_spleen8x16.nim`, 351 glyphs:
  ASCII, Latin-1, box drawing). Rejected for the console: stb_truetype
  (needs libm + malloc + a TTF; stays vendored for userspace TTF later),
  font8x8 (too small at 1280x800), Terminus (OFL, no gain over Spleen),
  Unifont (huge).
- VT parser — built a subset on Paul Williams' DEC parser states. Rejected
  libvterm (~10k LOC, libc + malloc — far beyond a VT100 subset) and st's
  parser (entangled with X11). Fixed storage, no allocation.
- Rasterizer — built (clipped fill/rect/line/1-bpp blit/scroll, ~120 lines).
  raylib's software renderer stays the plan for apps (task 41) — it needs a
  platform layer and libc we don't have in-kernel.

Mechanism: `serial.putChar` gains a `consoleMirror` hook (core stays
dependency-free); output updates only the character grid; the shell's idle
loop (`consoleGetChar`, which also reads keys from the `input` topic via the
keymap) flushes at most every 2 ticks, presenting only the damaged rectangle
(`virtioGpuPresentRect`). Crash reports call `consoleFlushNow` so they are
visible on screen.

**Race found by the pixel test:** ring-3 apps write (and scroll) the grid
while the shell task renders it, so rows shifted under the renderer and
damage was lost (duplicated lines, gaps). The flush now copies the grid and
takes its damage with interrupts off (~190 KB memcpy) and renders the copy.

Verified: `make test-devices` 11/11 — the screen equals the serial byte
stream rendered on the host by the same code (`tools/term_replay.nim`),
pixel for pixel, with keyboard input and concurrent ring-3 output.

## Region capabilities: ownership + lifetime holes fixed (2026-10-27)

Human asked for big data to move formally, with no unsafe shared memory, and
asked us to *test* what exists. The region-capability "zero-copy" mechanism
was a sketch. A probe showed: (1) `abiGrantRegion` let any task mint a
write cap on any slot number; (2) owner exit freed the slot while caps still
named it, and the next app was given that memory (cross-app use-after-free);
(3) freed handles still read as valid, and exiting tasks leaked every cap
(including the spawn-time `ipcCap`). Fixed locally, with no API change:
the owner holds a reference from `regionAlloc`; a slot is recycled, and its
user window closed (`regionOnRelease`), only at the last reference; only
the owner or a `capMemGrant` holder may mint (`capMayGrantRegion`); exit
revokes all caps (`capRevokeAllOf`). Regressions in `tests/test_zerocopy.nim`.
Still open: rights are not enforced on access, and tokens are global. The
formal model (owned / move / lend / sealed buffers + typed rings, enforced by
page rights or the type system) is PROPOSED in docs/proposals/bulk_data.md.

## Bulk data FROZEN; buffers SPAWNED (2026-10-27)

Human agreed to all seven decisions of docs/proposals/bulk_data.md v2, which is
now FROZEN. The API is `ipc/buffers.nim` (a stub returning `beNotImplemented`;
layouts pinned by `tests/test_buffers_api.nim`), implemented by the new
sub-project `subprojects/buffers/`.
1. **The rule:** mutable memory is never shared. Owned or sealed; move/lend;
   rings are the only concurrent sharing. Two lanes: ≤240 B inline (copied),
   larger by buffer (moved or lent).
2. **Dispatcher-brokered sessions:** control messages and session setup go
   through the dispatcher, which forwards handles in `tmTransit` (no map
   right, never touches data). Steady-state streams flow on direct session
   rings under dispatcher policy (resize/reprioritise/revoke). VISION axiom
   clarified accordingly.
3. **Budgets follow ownership.** The requester provides the buffer by
   default; servers never allocate on a client's behalf.
4. **Enforcement:** Stage A = 2 MB blocks, ownership flipped in batches at
   `ringSubmit` and at context switch. Stage B = per-app CR3, the next kernel
   milestone. **Resolves VISION open question 6** (signal: app_server is the
   first service that must be protected from its clients); SASOS keeps the
   shared space and enforces by type.
5. **Per-task handle tables**, with handles carried out-of-band in messages
   (≤4) and translated by the kernel. Replaces global region tokens: an ABI
   change for `grantRegion` / `capSend` / fs replies, migrated by the
   sub-project.
6. **WASM:** copy at the sandbox edge (v1), region-backed aperture (v2).
7. **Arena:** 128 MB in 2 MB blocks (tunable constant).

Rejected (from v1 and the survey of the option space): direct app→server
transfers bypassing the dispatcher (violates axiom 1); a kernel call per
transfer (too costly for audio/frames/packets; batching instead);
server-allocated reply buffers (lets a client exhaust server memory);
global/guessable tokens (authority by number); free-form shared regions with
"protocol discipline" (the unsafe status quo the human ruled out).

## Buffers enforced from ring 3; four latent memory bugs fixed on the way (2026-11-03)

`subprojects/buffers` Stage A now runs in the kernel (`kernel/buffers/kbuffers.nim`).
- **Memory windows** (`mm/memory_windows.nim`): the app regions (32–96 MB)
  and a 64 × 2 MB buffer arena (from 96 MB) are reserved in the physical
  allocator and identity-mapped with 2 MB pages. The arena shrinks to the
  RAM that exists.
- **Enforcement:** arena blocks are supervisor-only by default. At every
  switch (`onTaskSwitch`), and after each buffer syscall, the PD entries are
  set to exactly what the running task may access (User for any access, RW
  only for write); only changed entries are rewritten and invalidated.
- **ABI:** 7 syscalls (30–36: `bufCreate/Map/Close/Seal/Return`,
  `bufMsgSend/Recv`). Handles ride channel messages out of band (≤4 per
  `ServerMsg`); a dropped message cancels its transfers (`onMsgDropped`).
- **Verified** (`make test-devices`, `buftest`): create/map/seal/close and a
  buffer moved through a channel arrive intact. Use-after-move, a write to a
  sealed buffer, and a write while lent each fault and kill only that task.

Latent bugs found and fixed (each predates buffers):
1. **Nothing reserved the app-region range** (32–96 MB) in the physical
   allocator: DMA allocations would have landed in app memory once they
   passed ~9 MB.
2. **Regions 8–15 (64–96 MB) were not mapped**; the boot stub maps only
   64 MB, so a 9th concurrent app could not start.
3. **`getOrCreateTable` walked into 2 MB huge pages as if they were page
   tables:** mapping any DMA page inside the boot identity map wrote a fake
   "PTE" into the kernel's early heap (`earlyArena`). Fix: a huge entry
   means already mapped; `kernelMapPage` maps one page without `mapRegion`'s
   `?`, because…
4. **core/types' `?` raises a Defect instead of propagating the error**, so
   every `?` in the kernel is a panic on its first error, and
   `mapOnePage`'s "already mapped is fine" branch could never run. It is
   contained here (`kernelMapPage`) and logged as a seam: making `?` return
   is cross-cutting.

Also: `initStore` built a 32 KB temporary on the 16 KB boot stack, which sits
right above the boot page tables, and zeroed them (the CPU ran on in its
TLB until the first miss). It now initialises in place, and kernel builds
fail on any stack frame over 8 KB (`-Werror=frame-larger-than=8192` in
nim.cfg; the current kernel has none).

## RUI2 vendored and surveyed; render-server model proposed (2026-11-03)

Human: RUI2 (`kobi2187/rui2`) is to be the foundational GUI toolkit; raylib
gets ported; WASM apps send draw commands to a native raylib render server
(server provides). VISION now states that model as the default and the
experiment, with exceptions as measured ADRs, plus end-to-end budgets.
- **Vendored** `vendor/rui2` as a git submodule @0038051 (like wasm3/printf).
- **SURVEY** (docs/surveys/rui2.md):
  - **Model:** immediate mode, with per-widget cached render textures
    → the server needs app-id'd render targets.
  - **raylib surface:** 84 calls, ≈ 25 draw ops; shaders only for 4 SDF
    primitives + the modal backdrop, which already fall back
    → semantic commands.
  - **Threads:** one UI thread + one background worker + a Mailbox, which
    map onto actors.
  - **Direct rlgl texture ids** → app-chosen resource ids.
  - **Build:** no WASM build yet; cyclic widget trees need ORC.
  - **Text:** all of it is Pango/Cairo and synchronous
    → measurement must be app-local.
- **Prior art adopted for the server:** raylib 6.0's `rlsw` software
  renderer, used GPU-less upstream (ESP32), behind a `PLATFORM_NIMIX`.
  Rejected: our own rasterizer (rlsw exists upstream); GLSL (no GPU);
  Pango in the app or server (synchronous, heavy).
- **Proposals PROPOSED** (awaiting agreement):
  - docs/proposals/render_server.md: the hybrid app_server, one server with
    two faces, rlsw, picolibc lean, TSC clock;
  - docs/proposals/draw_protocol.md: flat binary records, app-chosen ids,
    semantic SDF ops, text measured locally over shared sealed fonts with
    stb_truetype on both sides.
- **Budgets:** counts (commands/frame, kernel calls/frame, idle frames)
  gate CI on any accelerator. Times (key-to-pixel ≤ 33 ms p95, frame
  ≤ 16.7 ms) are judged under KVM and only tracked under TCG.
- Vertical-slice tasks V1–V11 are in BACKLOG.

## Text engine: Pixie (pure Nim) on both sides; HarfBuzz later (2026-11-03)

Human: RUI is theirs to modify; prefer a pure-Nim equivalent where binding
Pango/Cairo is impractical. Surveyed (docs/surveys/rui2.md addendum):
- **treeform/typography** is retired, merged into **Pixie**.
- **Pixie** (pure Nim, MIT, active) parses TTF/OTF from bytes, kerns
  (kern + GPOS), typesets spans with wrapping, and returns positions and
  selection rects. That covers RUI's measure / wrap / caret / hit-test
  API. Its SIMD is amd64-only, so wasm32 takes the scalar path.
- **elcritch/harfbuzzy** is wrappers over the system HarfBuzz (C++) +
  FriBidi, **not** pure Nim.

Decision (proposal-level, inside draw_protocol §5; the human leans this way):
- Pixie typesets in the app and rasterizes in the server, over the same
  sealed font bytes, so measured equals drawn by construction.
- RUI gets a text-backend seam (Pango | Pixie) upstream.
- stb_truetype is dropped from the plan: it would put C and libm into
  every WASM app.
- **Parked:** ligatures, complex shaping, BiDi. Resolving signal: the
  first RTL/complex-script user. The path then is harfbuzzy behind the
  same seam once HarfBuzz and FriBidi are ported; `TEXT_RUN` already
  carries shaped glyphs, so the protocol doesn't change.

## WASM is for isolation only; fast ops run natively (2026-11-03)

Human: "wasm was only required due to its isolation. All the ops that need
to be fast may run on servers or elf helpers." Recorded in VISION (decision
principles). Consequences:
- **Text:** Pixie runs natively, as host imports (`text_*`) granted by the
  app's **userspace ELF WASM host**, and in the render server. It is not
  compiled into WASM and interpreted by wasm3. Synchronous, native speed,
  no IPC; the app holds only handles; same code and font bytes on both
  sides (draw_protocol §5).
- **Prerequisite promoted into the slice:** move wasm3 out of the kernel
  into a per-app userspace ELF host (BACKLOG V8). Native helpers must never
  run in the kernel.
- **Two native venues:** coarse/shared work goes to servers (render,
  decode, files); fine-grained synchronous work goes to ELF helpers (host
  imports). If the app's own code misses its budget under the interpreter,
  the exception is AOT that keeps WASM's isolation (wasm2c, RLBox-style;
  BACKLOG V12, parked until V9 measures).
- Rejected: running RUI's framework natively with app callbacks crossing
  into WASM. Closures and refs would cross the sandbox boundary on every
  handler; only leaf operations with plain-data arguments become imports.

## Kernel residency is historical, not design (2026-11-03)

Human: "if something runs in the kernel, it's only because the os started
with kernel decisions and kernel was all we had, so over time, these move to
their proper place. if it's not inherent and part of the design, then we
find where each component should reside." Recorded in VISION (decision
principles). Made concrete as the **residency map** in ARCHITECTURE.md:
- every kernel-resident component, classified as inherent (privilege or
  universal trust: scheduling, memory, interrupts, caps, IPC transport,
  buffer enforcement, crash output) or historical;
- for each historical one, its proper home and the blocker.

**Historical:** wasm3, the shell, the fb console/VT, all device drivers
(gpu, snd, input, net, blk, PS/2, RTC), VFS/FatFs, the ping/dispatch kmods,
the event topic registry.

The common blocker is **R0, device capabilities** (IRQ subscription, MMIO,
DMA buffers, PCI config): VISION open question 4's prerequisite, which
buffers (DMA-able, owned memory) now makes tractable. Migrations R0–R10
are in BACKLOG, ordered to coincide with the vertical slice: the render
server takes the GPU (R2/V6), the audio server takes snd (R4/V10), and the
WASM host leaves the kernel (R1/V8).

The kernel *model* still decides where a component runs: monolithic may
link a server in, by design. What changes is that no component is *forced*
into the kernel for every model.

## The raylib bridge: apps don't change; route decided per op (2026-11-03)

Human: commands-to-a-render-server means every RUI app must change; put a
bridge layer in between that decides whether to forward an operation to
raylib or create a command from it. Added to draw_protocol §7 (proposal):
- **The bridge** is a naylib-compatible `raylib`/`rlgl` module pair, so
  RUI and stock raylib programs compile against it unchanged.
- **Routing by class:** draw ops are routed per op; CPU image ops are
  always local; queries are answered locally from session state; window and
  input go to app_server when remote.
- **Backends:**
  - `direct`: inline forwards to in-process raylib, zero cost;
  - `remote`: commands; the only backend in WASM;
  - `hybrid`: per-op routing from server feature bits, encodability and
    policy, with counted local fallback through an uploaded texture.
- **Per-window switching** between remote and direct is VISION's exception
  mechanism, decided by policy rather than by rewriting the app.

Rejected: a pure command shim (forces every app onto one path and leaves
no fallback for ops the server lacks); changing RUI's call sites (RUI is
one of many raylib clients the bridge should serve).

## Render-server model + raylib bridge AGREED; P0 host prototype first (2026-11-03)

Human agreed ("let's do that") to the render-server model with the raylib
bridge, noting the possible performance penalty and the amount of support
work.
- **Status:** render_server.md is AGREED; draw_protocol.md is agreed in
  principle. The record set is frozen at V6 spawn, after P0 validates it.
- **Performance answered early, not at V9:** P0 is a host-only loopback
  prototype. The same screen goes through the bridge `direct` (raylib
  in-process) and `remote` (encode → decode → raylib) paths in one
  process. Equal pixels are the protocol conformance test; frame time and
  records/frame give the model's cost before any kernel work.
- **Pin raylib 6.2**, the latest release; `rlsw` and the `rcore_memory`
  headless platform are both present since 6.0.
- naylib master bundles raylib 5.6-dev (no rlsw, no memory platform), and
  RUI pins an older naylib. So **the bridge is our own naylib-compatible
  binding to raylib 6.2**, not a layer over naylib, and it absorbs the
  5.x → 6.x API differences.
- `rcore_memory.c` is also the template for `PLATFORM_NIMIX` (memory
  platform + damage blit to virtio-gpu).

## P0 result: the command path costs ~nothing; rasterization is the cost (2026-11-03)

`make test-p0` (host only, tests/p0): one RUI-shaped screen (each widget
cached in its own render target, parents composite, one widget changes per
steady frame), built twice from the same source against the raylib bridge
(`bridge/`). The direct build is in-process raylib 6.2 + rlsw, headless
(`rcore_memory`). The remote build encodes commands → loopback render
server → the same raylib.
- **Conformance:** remote pixels are **byte-identical** to direct (82,815
  painted pixels at 640×400).
- **Command budget:**
  - steady frame: **19 records, 424 B** (budget ≤ 200 / 16 KB; design
    estimate ~15 / 0.6 KB);
  - full repaint: 88 records, 2.2 KB.
- **Model cost:** encoding < 1 µs per frame. Over 3 × 200 steady frames,
  direct was 9.8–10.4 ms and remote 10.3–11.6 ms, a **~0.5–1 ms (~7%)
  difference inside run-to-run noise**. Not yet included: the IPC hop (one
  `ringSubmit` + a switch), measured on NimixOS in V9.
- **The real cost is rlsw raster time (~10 ms at 640×400 on this host):**
  RUI's steady frame recomposites the whole root and blits it full-screen.
  The lever is **damage-limited compositing** (scissor to the dirty rect;
  present only damage). That is a renderer change, not a protocol change.
  Recorded as the first optimisation for the render server (V6).
- **The bridge is our own naylib-compatible binding to raylib 6.2**
  (`rl_types`, `rl_c`, `rl_direct`, `rl_remote`, `rl_server`,
  `rl_protocol`). Direct = inline forwards; the server validates record
  lengths and session ids and stops a malformed frame.
- **Known for V5:** rlsw's colour buffer is R8G8B8A8, but the
  `LoadImageFromScreen` readback is vertically flipped with R/B swapped
  (it assumes GL's origin). `PLATFORM_NIMIX` blits from `swGetColorBuffer`
  directly, with a pixel test to pin orientation.

## V7a: RUI on the bridge, direct, via adapted naylib + a Pixie text engine (2026-11-03)

RUI's counter example builds **unchanged** and paints headless through the
raylib bridge's direct backend (`make test-v7`): raylib 6.2 memory platform
+ rlsw, Pixie text.

- **Bridge base = adapted naylib, not hand-written** (SURVEY: RUI re-exports
  naylib's whole type/enum surface, ~4,000 lines with RAII destructors RUI
  relies on). naylib v25.51.1 (pinned submodule, `vendor/naylib`) binds
  raylib 5.6-dev and hard-wires a GLFW build, so **adapt**, reproducibly:
  `tools/naylib_adapt.py` generates `build/bridge/naylib/` with (1) the
  build header replaced by raylib 6.2 from `vendor/raylib` (memory
  platform, rlsw, no GLFW/utils/raudio), (2) naylib's 5.x config `-D` flags
  dropped so 6.2's `config.h` applies, (3) the 6.2 ABI fixes
  (`DrawCircleGradient`, `ImageColorContrast`, `ImageDrawRectangleLines`,
  `UpdateModelAnimation`, `DrawCapsule(Wires)`), (4) naylib's Win32-clash
  renames back to upstream symbols (`rlRectangle`, `rlCloseWindow`,
  `rlDrawText`, ...). Each patch must match exactly once or the script
  fails, so a naylib bump surfaces drift instead of hiding it. Rejected:
  forking naylib (a second repo to keep in sync); hand-writing the 84-call
  surface (RUI uses the full types, not just the calls).
- **rlsw caps raised** to 512 framebuffers / 2048 textures (defaults 8/128):
  RUI keeps a render target per widget. Pools are heap handle tables, so
  the cost is small; the render server will want a per-session budget.
- **RUI changes ride as a patch set** (`patches/rui2/`, applied by the test
  runner) until they land upstream (V11): the text-engine seam
  (`text_engine` → Pango | Pixie, `pango_text` keeps its API and caches),
  the Pixie engine, and `-d:ruiNoGlfw` (RUI's two direct GLFW uses: idle
  wait sleeps, mouse-button hooks fall back to raylib polling). The Pango
  path still type-checks.
- **Upstream raylib 6.2 bug found:** `rlReadScreenPixels` flips rows for
  GL's bottom-left origin, but rlsw's `swReadPixels` already returns them
  top-down, so `LoadImageFromScreen` is upside down under rlsw (this also
  hits RUI's modal freeze). Our test unflips; the fix (skip the flip for
  `GRAPHICS_API_OPENGL_SOFTWARE`) goes upstream with V5.
- **Next (V7b): route at the C-symbol level.** The adapter can emit a
  remote variant whose routed procs `importc` our encoders (`exportc`)
  instead of raylib, leaving types, CPU image ops and queries as naylib.
  The routing table is then the hybrid mechanism, and apps still don't
  change.

## V7b: remote bridge by C-symbol routing; RUI remote == direct (2026-11-03)

RUI's counter example, unchanged, clicked three times through RUI's own
event router, renders **byte-identically** through the remote bridge (draw
calls → command records → loopback render server → raylib) and the direct
one, repeatably (`make test-v7`). Steady frames: at most **86 records /
1,016 B** (budget 200 / 16 KB); the first full paint 121 / 1.6 KB, plus
63 KB of glyph textures uploaded as blobs over the run.

- **Route at the C symbol, not the Nim proc.** The adapter emits a second
  naylib (`build/bridge/naylib_remote/`) where each proc whose C symbol has
  an `nxr_<Name>` in `bridge/rl_route.nim` imports that instead. Encoders
  are `exportc` with raylib's C ABI and P0's C-layout types, so there is no
  import cycle with naylib. The routed names come from rl_route itself and
  each must match exactly once, so the table can't drift. naylib's
  destructors, wrappers and every call site route with no Nim changes.
  Rejected: re-declaring naylib's API by hand (the 4,000-line surface again);
  a per-function generator from headers (the interesting cases, ids and
  syncs, are semantic anyway). This is also the **hybrid** mechanism: a
  routing table per symbol.
- **Headers:** naylib pushes `header: "raylib.h"` onto its procs, so the
  remote variant pushes a generated `nimix_route.h` instead (raylib.h +
  rlgl.h + the `nxr_` prototypes copied from 6.2's own declarations).
- **One record per raylib call**, executed server-side by the same function:
  that is what makes pixels identical (e.g. `DrawRectangleLines(int)` and
  `DrawRectangleLinesEx` rasterize differently). The record set is still
  frozen only at V6.
- **Ids:** app-chosen; a render target's id also names its colour texture.
  Destroys are idempotent (RUI frees a target's texture, then the target).
- **Refused locally, by design:** raw rlgl framebuffers (`rlLoadFramebuffer`
  → 0, so RUI takes its own `loadRenderTexture` path) and shaders (invalid,
  exactly as on rlsw, so RUI uses its non-shader fallback). No raw GPU
  objects cross the boundary.
- **Uploads ride as blobs** beside the stream (the loopback stand-in for
  moved/sealed buffers); `LoadImageFromScreen` is a counted **sync point**
  (NimixOS: a SNAPSHOT command, no readback).
- **Hardening:** every decoder read is bounded by its record; a short record
  fails the stream (P0's decoder could read past a record before).
- **Determinism note:** RUI's hover fades are time-based, so captures wait
  for them to settle; direct differed from itself mid-fade.
- **Observed for V6/RUI:** a label change costs ~63 records, because RUI
  recomposites up the tree to the root. Within budget; damage-limited
  compositing (P0 finding) also shrinks this.

## GPU acceleration parked (2026-11-03)

Asked whether to use QEMU's accelerated GL. Survey: QEMU 8.2 in this
environment has `virtio-gpu-gl` (virgl, virglrenderer 1.8.8); Venus (Vulkan),
gfxstream and DRM native context need QEMU ≥ 9.2, and DRM native context
also a host GPU. Every option's guest side normally means Mesa or a Linux
DRM driver. The fitting design, if needed: a small rlgl backend that speaks
virgl's command stream for raylib's GL subset, inside the render server
only (the bridge and the server-provides model keep apps, RUI and the
protocol unchanged). **Parked** (human: "can do a lot without it"; VISION
Q7, BACKLOG V13). Signal: V9 shows the server missing its frame budget
after damage-limited compositing. rlsw stays the floor and the pixel-exact
test reference (GPU output is not bit-identical across hosts; this
container has no host GPU, so virgl would run on llvmpipe).

## V3: fine clock = TSC calibrated against PIT channel 2 (2026-11-08)

**Survey.** Prior art: Linux's `pit_calibrate_tsc` / `quick_pit_calibrate`
(PIT ch 2 one-shot polled through port 0x61 bit 5), the clocksource
mult/shift form, vDSO/pvclock (apps read a kernel-published page and use
their own rdtsc), CPUID leaf 0x15 (no help under TCG), HPET/ACPI PM timer
(more hardware, nothing the PIT gate doesn't already give for this target).
**Adopt the technique, build the code** (it is ~100 lines; owning it is
cheaper than a dependency).

- **Pure math apart from the driver:** `core/tsc_clock.nim` (mult/shift,
  rounded multiplier, two-half 64×32 product, exact for any delta while the
  result fits 64 bits) is host-tested against an exact `__int128`
  reference: ~1 ppb at ≤ 10 GHz, 1 MHz..100 GHz accepted, monotonic,
  clamped before base. `drivers/tsc.nim` is only ports + rdtsc + the global.
- **Calibration:** median of five 30 ms PIT-ch2 windows. Observed under
  QEMU TCG: 2300 MHz, windows spread 0.03–0.1 % (host scheduling jitter in
  the poll loop), so the median, and a longer window than the first try
  (3 × 20 ms spread 0.16 %). Interrupts are off; channel 2 doesn't touch the
  100 Hz tick on channel 0.
- **Evidence (the independent cross-check):** `make test-structured` sleeps
  100 PIT channel-0 ticks and compares with the TSC: 999–1000 ms vs 999 ms
  expected over five boots (gate: 1 %). An earlier version of this test
  failed (988 ms) and the cause was the test, not the clock: a sleep "until
  the tick count reaches N" ends on a tick edge, so starting mid-tick
  measures 99–100 periods. The test now starts on an edge.
- **Assumption (QEMU only, per VISION):** invariant TSC. TCG derives TSC and
  PIT from the same virtual clock. A hardware port would check CPUID
  0x80000007 and fall back to the PIT.
- **Not decided: exposure to apps (V3b, cross-cutting ABI).** The BACKLOG
  said "`nanoTime` syscall". VISION's budget is ~1 kernel call per frame and
  raylib's `GetTime()` runs every frame, so a syscall per read is the wrong
  shape. Options: (A) syscall; (B) a read-only time page (base, mul, shift,
  hz, valid), mapped into every task, read with the app's own rdtsc and the
  same `clockNanos`: zero kernel calls, consistent with "kernel-written,
  user read-only, never mutable-shared" (written once at boot); (C) B with A
  as the fallback when `valid` is false. **My pick: C.** Open: where the page
  lives (a fixed read-only user mapping in each app window vs a sealed
  buffer lent at spawn). Waiting for the human.

## V2: picolibc is the libc/libm for server and app ELFs (2026-11-09)

Human: "Allow picolibc, can be trusted. I assume musl is heavier? If so pick
picolibc." (Yes: musl is a complete Linux-syscall libc; its pieces would be
extracted and its syscall layer replaced, picolibc is built for exactly this.)

**Survey** (what raylib 6.2 + rlsw need): compiled against glibc's headers
the objects leave 110 symbols undefined: ~18 fortify/stack-protector (the
distro compiler's defaults; gone with `-U_FORTIFY_SOURCE
-fno-stack-protector`), ~26 math, ~30 file/OS, the rest plain libc. Options:
- **picolibc** (BSD-3, newlib-derived, tinystdio, libm from fdlibm and ARM
  optimized-routines; designed for freestanding targets that supply a few
  hooks) — **adopted**.
- musl — rejected: heavier, built around Linux syscalls.
- our own libc — rejected: `printf`/`scanf`/`strtod` and a libm are the
  parts that are expensive to get right, and a mature one exists.

**Result** (`make test-v2`, CI too):
- picolibc builds from the pinned submodule in ~10 s with `tools/picolibc_build.sh`
  (freestanding x86-64, PIC, no red zone, no stack protector, no TLS,
  global errno, no math errno, no threads).
- Compiled against **picolibc's own headers** (`-nostdinc`; glibc's headers
  have a different `FILE`, `errno` and locale), raylib + rlsw link needing
  **exactly 31** symbols from the OS, pinned in `tests/v2/expected_os_symbols.txt`
  so a raylib bump that starts needing something new fails the test:
  `_exit`, `open/close/read/write/lseek`, `stdin/stdout/stderr`, the
  directory and file calls (`stat access opendir readdir closedir getcwd chdir
  mkdir rename unlink readlink`), `clock_gettime gettimeofday nanosleep`, the
  heap bounds `__heap_start/__heap_end`, and refusing stubs for
  `fork execve waitpid fcntl tcgetattr tcsetattr`. Everything else (string,
  malloc, qsort, printf/scanf/strtod, the whole libm) is inside picolibc.
- picolibc's libm is within **1 ULP** (0 for sqrt/fmod) against correctly
  rounded references over 7,600 samples, run natively. raylib draws with
  these functions, so an inaccurate one would show as subtle pixel
  differences between machines and render paths.
- A first run of the libm test failed on `sincosf` for every sample, and the
  cause was the test: without `_GNU_SOURCE` the function isn't declared, C
  then passed the `float` as a `double`. The test now compiles with
  `-D_GNU_SOURCE -Werror=implicit-function-declaration`.

**Next, V2b ("libnimix"):** the OS layer implementing those 31 symbols over
the Nimix ABI: fs through fs_server, time from the time page (V3b), sleep
through `nimixSleep`, heap bounds from V4. It is the seam where "POSIX-shaped
C" meets "capability OS", so it is also the natural place to teach how the
two differ.

## V3b: the clock reaches apps through a read-only time page (2026-11-09)

Human: "whatever is more lightweight and efficient." Built as option C of
§V3 minus the syscall (see below).

- **The page:** `TimePage` (`core/tsc_clock.nim`), 40 bytes, magic `"NIMIXTIM"`,
  version, valid, base, hz, mul, shift. Layout pinned offset by offset in
  `tests/test_tsc_clock.nim`. It lives at 224 MB (`TimePageAddr`, checked at
  compile time to be `ArenaBase + ArenaSize`) in **its own 2 MB window**:
  rights are per huge page, so sharing a window with anything else would open
  that to ring 3. The kernel writes it once at boot (before any task runs,
  supervisor-only), then `publishTimePage` maps it **user read-only** for
  every task. Because nothing writes it afterwards, readers need no lock; if
  recalibration is ever added, add a sequence counter first (noted in the
  source).
- **Apps:** `apps/nim/nimix_time.nim` `nanoTime()` = the app's own `rdtsc` +
  the same `clockNanos` the kernel uses (tested equal for every frequency).
  Zero kernel entries per read, which is what raylib's per-frame `GetTime()`
  needs against VISION's ~1 kernel call per frame.
- **Evidence (QEMU, `make test-devices`):** a ring-3 `clocktest` measures
  3 s of PIT ticks as 2998 ms (+-1 % gate); writing the page raises #PF in user
  mode and kills only that task; the shell survives.
- **Fallback without a new syscall:** if the page isn't valid (PIT dead at
  boot), `nanoTime()` returns `nimixUptimeSecs()` seconds. This replaces the
  "`nimixNanoTime` syscall as fallback" of §V3: the path never runs on the
  QEMU target, and a new syscall number costs six tables (enum, symbols,
  dispatch, vtable, header, stub) for code that would never execute.
- **The window is mandatory:** apps read the page without asking, so a VM too
  small for it (under 226 MB) now fails at boot (`initMemoryWindows`), as the
  other windows do, instead of faulting in every app. The default VM is 256 MB.
- **Not measured:** the `clocktest` read cost printed under QEMU TCG
  (~1.8 µs) is TCG's emulated `rdtsc`, not the design's cost; on KVM or real
  hardware `rdtsc` is tens of cycles, but that is an expectation, not a
  measurement. V9's benchmark should measure it on KVM.
- **Why this is the sealed idea in a fixed place:** the buffers model allows
  sharing immutable data and forbids sharing mutable data. The time page is
  immutable after boot; a fixed address (instead of a lent buffer handle)
  because every task needs it and a handle would add a call per task.

## V2b: libnimix — C programs run on NimixOS (2026-11-09)

Goal: the 31 OS-layer symbols of §V2, implemented over the Nimix ABI, so raylib
and any C code run here. **Done:** `libctest` (a plain C program: printf with
floats, sscanf, strtod, qsort, 8 MB of malloc/realloc, libm, nanosleep, a real
date, files written and read back on the FAT disk, directory listing,
refusals, arguments) passes 42 checks under QEMU; raylib + rlsw + picolibc +
libnimix link with nothing unresolved (the golden "31 symbols" file became
"zero").

Design choices (each with what was rejected):
- **C, compiled against picolibc's headers**, not Nim: the consumers are C and
  must agree with picolibc's `FILE`, `DIR`, `struct stat`; re-declaring those in
  Nim would be a second copy to drift. Rejected: Nim `exportc` shims.
- **Heap = one owned arena buffer** created on the first `sbrk` (V4 in use). 16 MB
  default (`-DNIMIX_HEAP_BYTES` to change), inside the 32 MB task budget.
  Rejected: a static `.bss` heap (the app slot is 4 MB).
- **Clock without a syscall:** `clock_gettime` reads the time page (V3b) with the
  program's `rdtsc`; the C reader is bit-identical to the Nim one (63 shared
  golden vectors, regenerated from `core/tsc_clock.nim`).
- **`nanosleep` never returns early but can be one tick (10 ms) late:** sleeps
  all but the last two ticks, then yields until the moment. Precise waking
  needs a one-shot timer (LAPIC/TSC-deadline): parked (V2c). Measured: 250 ms
  requested, 260–265 ms observed.
- **Files: a whole-file model over the VFS ABI** (read all on open, write back
  on close). The ABI is path-based and whole-file because that is what the
  in-kernel VFS exposes: ambient authority, flagged in the source and README as
  an interim seam. It is also what a lent-buffer `fs_server` will look like to a
  program, so program-facing code survives the swap (V2c).
- **Refusals are design:** `fork/execve/waitpid` (programs are started by the
  dispatcher with capabilities), `tcgetattr/tcsetattr` (no controlling
  terminal), `fcntl` (no inherited descriptors), `mkdir/rename/unlink/readlink`
  (no ABI calls yet) return -1 with an errno and a stated reason.

Two real bugs this work exposed, both fixed:
1. **The ring-3 entry stack was 8 bytes misaligned.** The SysV ABI enters a
   function with `rsp ≡ 8 (mod 16)`; `procSpawnRing3` set `rsp` to the
   16-aligned top, so aligned SSE stack stores (`movaps` in `printf`) raised
   #GP (found by symbolizing the fault: `vfprintf`, `movaps %xmm0,-0x80(%rbp)`).
   Nim apps never use aligned SSE stack stores, so it stayed hidden since
   ring 3 was first brought up. Now `entryRsp = (top & ~15) - 8` with a zero
   return address (a stray return from `appMain` faults at 0). `libctest` has
   a regression check.
2. **`nimixFsRead` could not say "buffer too small".** The FAT driver returned
   `fTooBig` and the VFS wrapper flattened it to -1, the same as "not found", so
   a C `fopen` of a 260 KB file looked like ENOENT. Contract now: **-2** means
   the file exists but is larger than `len` (retry with more room), -1 any
   other failure; documented in `nimix_abi.h`.

Also: `kernel/abi/nimix_abi_stub.c` held two things, the weak syscall stubs and a
mini-libc for Nim's standalone runtime (`malloc`, `memcpy`, `fprintf`...), which
collides with picolibc. The ABI half moved to `nimix_abi_weak.c` (built
without optimisation: at -O0 even empty stubs are ≥ 16 bytes, which the loader's
16-byte trampoline needs); the Nim stub object still includes it unchanged.
Building the disk image (`disk-add-apps`) now builds C apps, so it needs
meson + ninja (`apt install meson ninja-build`).

## The kernel must not touch FPU/SSE state; new tasks start clean (2026-11-09)

**Symptom:** CI failed `libctest: FAIL sinf` on the runner, once, while the same
binary passed locally every time (1 check of 42, wrong value of a pure
function). Not loosened: a wrong float from a deterministic function is a
corrupted register until proven otherwise.

**Cause (two kernel bugs, found by making the failure deterministic):**
1. **The kernel clobbered the program's xmm registers on every timer tick.**
   The kernel was built without `-mgeneral-regs-only`, so its C code used SSE
   (`objdump` of the kernel: ~1,380 SSE/x87 instructions). Interrupt entry
   saves only the general registers, and `fxsave` happens later, only when the
   handler decides to switch tasks. A tick landing in a user float computation
   left the kernel's values in `xmm0` when the program resumed. Rare (needs a
   tick inside a window where a value is live in an xmm register), so it hid:
   Nim apps seldom hold floats across many instructions; C code with libm does.
2. **A new task inherited the previous task's FPU/SSE state.** `claimSlot` zeroed
   the task and `fpuValid=false` made the first switch-in skip `fxrstor`: a leak
   of one task's registers into the next, and nondeterministic start state.

**Test first** (`fputest`, `make test-devices`): load all 16 xmm registers and
the x87 stack, spin ~8 timer ticks in pure assembly, compare. On the unchanged
kernel it failed deterministically ("xmm0 changed"; "new task does not start
with cleared SSE registers"), which turned a one-in-forty flake into a
reproducible failure.

**Fix:**
- `-mgeneral-regs-only` in `nim.cfg` (kernel only): kernel code can never touch
  x87/SSE state, as in Linux (which builds with `-mno-sse -mno-mmx
  -msoft-float`). That makes "save FPU state only on task switch" correct.
  Verified on the binary: 0 SSE/x87 instructions in all three kernel models
  (was ~1,380). The kernel uses no floating point, so nothing else changed.
- `claimSlot` gives every task the System V default FPU image (FCW 0x037F,
  MXCSR 0x1F80, MXCSR_MASK 0xFFFF) and `fpuValid = true`, so the first switch-in
  restores a clean state.

**Rejected:** saving FPU state on every interrupt entry (fxsave ≈ 512 bytes of
stores per tick, per IRQ, to defend against code we control); loosening the
`sinf` tolerance (would have hidden it); retrying the CI job (would have hidden
it).

**What it says about the design:** the user/kernel boundary includes *register
state*, not only memory. A capability OS that isolates pages but lets a timer
tick rewrite a program's registers has not isolated the program. The same
reasoning applies to anything the kernel does on a task's behalf: it may use
only what it saves.

## A failing host test could not fail the build (2026-11-09)

**Found by accident.** While adding two syscalls I touched files that
`tests/test_syscall_table.nim` depends on, which forced Nim to recompile it, and
it failed: `no weak stub in nimix_abi_stub.c for nimixWrite`. It had been failing
since V2b moved the weak ABI stubs to `nimix_abi_weak.c`, i.e. for a whole
milestone. `make test` exited 0 and printed "All tests passed"; the PR's CI,
which compiles from a clean checkout, showed the stack trace in its log and
stayed green.

**Two separate faults:**
1. **The test binary exits 0 after an unhandled `AssertionDefect`** (it prints
   `Error: unhandled exception ...` and `main` returns 0; verified with gdb and
   strace: `exit_group(0)` from `__libc_start_call_main`). A minimal program with
   the same flags and imports exits 1 as it should, so something about this
   test's run state turns the failure into success. **The cause is not found**;
   I did not keep digging because the guarantee does not need it.
2. **A stale binary hid the failure locally.** The test reads C files with
   `staticRead`, which Nim's incremental build does not track, so changing those
   files did not recompile it and the old passing binary ran again.

**Fix (the guarantee, not the cause):** `tools/check_run.sh` runs every host
test and fails on a non-zero exit **or** on Nim's `Error: unhandled exception`
marker, whatever the exit code says. All three host-test loops (plain, valgrind,
ASan), `test-arc` and the CPS run go through it. With it in place the whole host
suite was run: `test_syscall_table` was the only hidden failure.
`test_syscall_table` now reads both stub files and again checks something.

**Rejected:** just fixing the one test (leaves every other test one refactor
away from the same silent failure); retrying until it fails (it is
deterministic once it recompiles).

**Open, cheap to close later:** why that binary returns 0 (the output-based
guard works, but an exit code that lies is a trap for the next person), and
whether `staticRead`-based tests should force a rebuild.

## V5a: display ABI v1 (2026-11-09)

Proposal `docs/proposals/display_abi.md`; my pick was built (human: "go
according to your picks"; the ABI is two calls, so redirecting is cheap).
**Option A:** the program renders into a buffer it owns and calls
`nimixDisplayPresent`; the kernel validates, copies the rectangle to the
scanout and flushes it. Rejected for now: mapping the scanout into the program
(needs device capabilities R0/R2 and lets a program write memory the GPU reads),
and a write-style stream. The calls survive the later move: `Present` takes a
buffer handle today and a lent surface or compositor target tomorrow.

Built: `nimixDisplayInfo` (width, height, format B8G8R8X8, stride) and
`nimixDisplayPresent` (handle, stride, source rect, destination). Ownership is
implicit: the first successful present owns the screen, the kernel console stops
painting (its grid keeps filling), a second task gets -2, and exit/kill/fault
releases it and repaints the console (`displayRelease` in task cleanup).

**Every access is checked, and the checks are host-tested** (`display_checks`):
rectangles against the buffer's size and stride and the display, all in 64-bit
arithmetic so no 32-bit values can wrap into a valid-looking request; the
buffer is read only through the buffers store (`kbufReadable`: a buffer moved or
lent away cannot be shown); the request struct is copied once (no checking a
value that can change); and **its address must lie in the caller's own region or
the buffer arena**. Today no other syscall validates user pointers (the
shared address space makes that a confused-deputy risk); that wider gap is
recorded as a seam, and these two calls do not add to it, since `Info` writes
through a user pointer.

**Test:** `gfxtest` (C, ring 3) first makes ten bad requests that must each be
refused and must not take ownership (zero width, a row past the buffer, a
narrow stride, off the display, a negative destination, a handle it does not
hold, a short struct, NULL, a pointer into the kernel for the request and for
the info output), then presents; the harness's QMP screendump of the virtio-gpu
region equals the pattern recomputed on the host for all 256,000 pixels.

**A race, found by that test (nondeterministic at first: our frame showed in
some runs and the console in others):** the console's flush runs in the shell
task and can be preempted half-way through painting. A program that took the
display then drew its frame, and the shell resumed and painted console pixels on
top of it. `gSuspended` was only checked at the start of a flush. Fix: a
handshake. A flush sets `gInFlush` BEFORE it checks `gSuspended` (so there is no
window in which the new owner sees "no flush running"), and taking ownership
waits, yielding, for `gInFlush` to clear, bounded to 50 ticks so a flusher that
died mid-paint cannot hang the display. 6 of 6 runs after the fix. This is the
same family as the console race the original pixel test found: two writers to
one framebuffer need an ownership protocol, not just a flag.

## V5b: raylib 6.2 runs on NimixOS (2026-11-09)

A ring-3 C program (`apps/c/rldemo`) draws with plain raylib calls (shapes,
gradient, rounded rectangle, ring, text) on rlsw and presents through the display
ABI. **Done-check met:** the QMP screendump of the virtio-gpu equals the host
render of the same scene, all 256,000 pixels, and four real colours are asserted
independently of the comparison.

- **PLATFORM_NIMIX by a generated overlay, not a vendored copy.** raylib picks
  its platform with `#include "platforms/rcore_memory.c"`, and a quoted include
  looks in the including file's directory first, so nothing outside can replace it.
  `tools/raylib_nimix.py` builds `build/raylib-nimix/src` as symlinks to the
  pinned tree plus one generated file: the memory platform with 9 substitutions,
  **each of which must match exactly once**, so a raylib bump that moves the text
  fails loudly (the same discipline as `naylib_adapt.py`). Rejected: copying the
  file into the repo (a second copy of third-party code to keep in sync), and
  `ld --wrap` (the call is inside one translation unit).
- **What changed vs the memory platform:** the framebuffer is an *owned arena
  buffer* (a task can only present memory it owns); `SwapScreenBuffer` presents
  through `nimixDisplayPresent` (one kernel call per frame); `SetWindowPosition`
  places the window; the termios/`getchar` input polling is gone.
- **An upstream quirk found, and pinned:** in raylib 6.2 a
  `PIXELFORMAT_UNCOMPRESSED_R8G8B8A8` readback from rlsw delivers the bytes
  **B, G, R, A** (SKYBLUE, R=102 G=191 B=255, reads back as 255 191 102 255; the
  same quirk as the `LoadImageFromScreen` note in §V7a). By luck that is exactly
  the display's native B8G8R8X8, so the bytes go straight through with no
  conversion. My first version swizzled R/B "correctly" and produced wrong
  colours; the host reference writer had to learn the quirk too. The test
  `raylib-colours` asserts real colours on screen (SKYBLUE, GREEN, MAROON,
  RAYWHITE), independent of the pixel comparison, so if upstream fixes the
  readback this **fails loudly** instead of silently swapping red and blue.
- **Exact equality held** although the host used glibc's libm and NimixOS uses
  picolibc's (≤ 1 ULP apart): this scene lands on no rounding boundary. A scene
  that did would differ by a pixel, which would be a finding about the libm
  difference, not noise to be thresholded away.
- **Program images:** the first build was 1.1 MB and the shell answered
  "Unknown command" because it reads programs into a fixed **512 KB** buffer
  (`diskFileBuf`), a misleading message for "too big". Linking with
  `--gc-sections` (code compiled with `-ffunction-sections`) and `--strip-debug`
  (picolibc's objects carry DWARF) gives **248 KB** (libctest 260 to 66 KB) and
  keeps the symbol table the loader needs for `appMain` and the ABI stubs. The
  512 KB limit and its error message are a seam (V5d).
- **A scene bug of my own:** the first demo had no triangle. raylib's
  `DrawTriangle` wants counter-clockwise vertices and culls the other winding. I
  only saw it because I looked at the host render before trusting the comparison.
- **Not yet:** damage (a full frame is converted and copied per `EndDrawing`: raylib
  tracks no damage, the V6 render server will know it from the command stream);
  input (V5c: evdev events on the `input` topic into raylib's key state); the
  display is not cleared on taking ownership (the console's old pixels show around
  a window smaller than the screen).

## V5c: keyboard input into raylib (2026-11-10)

`rlkeys` (a raylib program): D/A and the arrow keys move a square, typed characters
are collected, Q quits. The test injects real key events through QEMU's virtio
keyboard and checks three things: the square moves on the screen (pixels), the
program received exactly the key sequence D D D Right Left Left Q and the characters
`ddd`, and the shell received none of it.

- **Input follows display ownership.** The shell does not wait for a foreground
  program, and the event bus delivers a copy of every key to every subscriber, so
  typing into a raylib program would also have typed into the shell's command line
  (executed on exit as "Unknown command"). While a program owns the display
  (`consoleInputGrab`, set and cleared with the display ownership) the console still
  drains its key queue, so it cannot fill, but acts on nothing, and resets its
  modifier state at each hand-over so a held shift cannot stick. This is a first,
  deliberately simple "focus": the display owner gets the keys. A real focus model
  arrives with windows (V6).
- **Two keymaps, one authority.** The platform needs evdev to raylib `KeyboardKey`
  values and to characters, in C. `input/evdev_keymap.nim` stays the authority for
  characters: `gen_key_vectors.nim` writes 1,024 vectors (128 codes x 8
  shift/caps/ctrl combinations), and both the Nim test and the C test
  (`tests/libnimix/test_keymap.c`) must reproduce them, so neither can drift. The
  C test also includes `raylib.h` and checks all 81 mapped keys against raylib 6.2's
  own enum, so a renumbering upstream fails there. Same technique as the clock.
- **Two input bugs, found by watching the data and not by guessing:**
  1. **Taps.** A tap delivers press and release together. If both land in one frame,
     raylib's edge-based `IsKeyPressed` never sees the key (state ends "up"). Fix: a
     release of a key that went down in the same poll is applied at the start of the
     next poll, so a tap is down for exactly one frame. (Two taps in one frame are
     still one edge: that is raylib's polling design; `GetKeyPressed` sees both.)
  2. **An upstream bug in raylib's memory platform:** its "previous key state" copy
     loop covers only the first 260 keys (an Android limit it inherited). For
     everything above, such as the arrows, Home/End and F-keys, the previous state
     stays 0 forever, so `IsKeyPressed` fires on every frame the key is down. It
     showed as one arrow press moving the square two steps while D (key 68) was
     exact. The log (key 262 -> step 4, step 5) pointed at the platform, not at
     delivery. Fixed with one more exact-match substitution in
     `tools/raylib_nimix.py` (cover `MAX_KEYBOARD_KEYS`).
- **A flaky test, fixed by finding its cause.** The first test sent keys 0.25 s
  apart and failed intermittently. The key sequence was always right but the
  position was not: under TCG a frame is slow enough that two taps could land in one
  frame, which is one edge by design. The test now waits for the program's own
  acknowledgement (its log line) before sending the next key and asserts the exact
  sequence. A fixed sleep would only have hidden it.
- **Not yet:** mouse and touch (no pointing device in the launcher or on the event
  bus: V5e); key-repeat rate and delay are the keyboard's; no input method for
  non-US layouts (the Nim keymap is US-only too).

## The ASan/UBSan job must not use refc (2026-11-10)

**Found by CI** on PR #6: `make test-asan` failed on the new `test_key_vectors` with
`runtime error: member access within misaligned address 0x7 ... FreeCell` in Nim's
`system/alloc.nim`. It reproduced locally.

**Diagnosis (by elimination, not by guessing):** a 20-line program that only splits and
parses the 1,026-line vector string crashes the same way. Turning off UBSan's alignment
check turns it into a real `SEGV on unknown address 0x2` inside the allocator, so it is
a genuine crash and not a sanitizer false positive. `-d:useMalloc` is not the cause
(still crashes without it). **`--mm:refc` + AddressSanitizer crashes once the garbage
collector runs a cycle**; `--mm:arc` with the same flags is clean. Earlier tests
allocated too little for the GC ever to run, so the job passed and hid the problem.

**Fix:** the sanitizer job builds with `--mm:arc` (one flag, with the reason in the
Makefile). The whole ASan+UBSan run is clean with it, including every older test, and
the sanitizers now see every allocation, which is what the job's own comment said it
was for. Rejected: making the new test allocation-light so the GC never runs (it
would leave the next test that allocates to fail the same way, and the job would
still be checking less than it claims), and `-fno-sanitize=alignment` (it would turn a
real crash into a different real crash, and the alignment check is what found the
misaligned kernel stack earlier).

**Left as it was:** the valgrind job still uses refc with `tests/valgrind.supp` (the
documented refc stack-scan false positives); it passed in this CI run.

---

## 2026-11-12 — V5f: display ABI v2, modes (human's point)

**Context.** The human: an OS switches to a graphics mode for a graphics session, not the boot
shell's mode. Until now there was exactly one mode, fixed at boot.

**Decision.** Two syscalls (39 `nimixDisplayModes`, 40 `nimixDisplaySetMode`); the owner switches to a
listed mode; the screen is cleared; the boot mode and console return when the owner ends. Details
and rationale in `docs/proposals/display_abi.md` §v2. Mechanism: a smaller mode is a prefix of the
boot framebuffer (new 2D resource attached to the same DMA memory, ids alternate), so no allocation.

**Rejected:** scaling a fixed mode at present time (per-frame cost, does not fix stale margins; may
return on top, in the render server); EDID-derived modes (host-window property, not an OS one);
allocating a framebuffer per mode (can fail late; needs a free for DMA pages we do not have).

**Seams / left open:** modes larger than the boot mode (needs the framebuffer sized for the maximum:
V4b). The console now clears its background when it resumes, which also settles the V5d item
"clear the display when ownership ends".

**Test finding:** the restore check needs polling, not one sleep: the console repaints in batched
flushes and the prompt line can land after a fixed delay. It now polls until the screen equals the
host replay.

---

## 2026-11-12 — V5e: pointer input (mouse, tablet) into raylib

**Context.** A graphical OS needs a pointer. The launcher already passed `virtio-mouse-pci`, but
the driver found only the first virtio-input device (`pciVirtioFind` returns one match), so the
mouse was never read.

**Survey.** Prior art: Linux `virtio_input` (one driver instance per device; evdev events);
raylib's own platforms (GLFW/SDL) for the frame bookkeeping the memory platform lacks.
Adopted the evdev model unchanged (the keyboard path already used it); built the driver
instancing (up to 4 devices, one merged stream, one IRQ handler draining all) because the existing
driver was single-instance by construction.

**Decisions.**
- Both pointer kinds are supported: a **tablet** (EV_ABS 0..32767, scaled to the display: the right
  device for a VM window, no capture) and a **mouse** (EV_REL, accumulated into a cursor clamped to
  the display). Buttons are EV_KEY 272..274; the wheel is EV_REL REL_WHEEL. The launcher passes all
  three input devices.
- The scaling/clamping/button maths is a pure header (`libnimix/nimix_pointer.h`) with a host test,
  like the keymap; raylib's `MouseButton` enum is checked against it.
- raylib's memory platform has no mouse bookkeeping: the generator adds the per-frame rollover
  (previous position and buttons, wheel reset) and the same "a click's release is held one frame"
  rule the keys use, so a click shorter than a frame still gives both edges.
- The OS does not draw a cursor: programs draw their own (raylib's model), and a system cursor is
  the render server's (V6) job.

**Bug found by the test:** the console's key reader converted every event value with a checked
`int32(uint32)`; a relative move of -3 (0xFFFFFFFD) is a RangeDefect, i.e. one mouse move would have
panicked the kernel. It casts now. The `pointer` test sends a negative relative move on purpose.

**Left open (V5e):** touch and gestures; a focus model beyond "the display owner gets all input"
(needs windows, V6); `SetMousePosition` / cursor lock (no cursor ownership yet).

---

## 2026-11-12 — V14: ring-3 syscall arguments are checked at the gate

**Context.** The standing seam from V5a: only the display calls validated the pointers a ring-3
program passes; every other syscall copied from or to whatever address it was given, with the
kernel's own rights. Any program could read or write kernel memory, another task's region or
another task's buffers through `nimixFsRead`, `nimixGetArgs`, `nimixWrite`... A hostile-argument
program (`abifuzz`) was written first, to see what breaks.

**Decision.** One table, one check, at the gate:
- `kernel/abi/user_args.nim` (pure, host-tested) says, per syscall, which arguments are pointers and
  how big the memory behind each must be: NUL-terminated strings (<= 512 bytes, inside one range),
  buffers (pointer + length argument, element size, overflow-safe), fixed structs (optional or not),
  and whether the kernel reads or *writes* through it. A call whose pointers leave the caller's own
  memory is refused at `syscallDispatch` (returns -1; 0 for the two token-returning calls) before
  any kernel code runs. The first eight refusals are logged.
- "The caller's own memory" = its region, plus the arena blocks the buffers store currently grants
  it: read for what the kernel reads, **read-write for what it writes** (`kbufAccessible`, from the
  page rights already applied per task). So a sealed or borrowed buffer is not a target for a
  kernel write, and another task's buffer is not reachable at all. This closes the arena seam the
  first draft of this decision had left open.
- Host test cross-checks the table against the ABI vtable by reflection: every syscall with a
  `pointer` or `cstring` parameter must have a spec, with the same count, and the refusal value
  must match the return type. A new syscall cannot be added without deciding how its pointers are
  checked. `BufMsgHandles`' size is asserted against the table at compile time.

**Rejected:** validating inside each syscall implementation (the same code runs for kernel tasks
that legitimately pass kernel pointers, and it spreads the policy over 20 places); killing the task
on a bad pointer (a refusal code is what a program can handle, and what Linux's EFAULT does);
page-table walking per byte (the region/arena ranges plus per-block rights are exact for our layout
and cheap).

**Bugs the hostile program found (both fixed, with host tests):**
1. `nimixMapAnon(size <= 0)` hit an `assert` in the kernel: any ring-3 program could panic it.
2. `sipAlloc` with a negative size (e.g. -16) wrapped `bump + aligned` and moved the bump pointer
   BACKWARDS: later allocations overlapped earlier ones. Sizes are now range-checked first.

**Left open:** a pointer to the *app's own region* that the kernel treats as writable also covers
its code pages (the region is one range; W^X inside a region is a loader matter); `nimixChanCall`'s
5th argument (replyBufLen) cannot cross the 4-register gate, so it is always 0 (a latent API
defect, recorded in the spec table); blocking calls (`nimixSleep` with huge ticks) are the
program's own affair. TOCTOU: the kernel is not preempted between check and use on a single CPU,
and other tasks cannot remap a region; revisit with SMP.

---

## 2026-11-13 — V6 decomposition proposed; frame cost measured on NimixOS

**What.** `docs/proposals/render_server_v6.md` (PROPOSED, nothing frozen): the three interfaces to
freeze (display ABI, client protocol, input), twelve decisions with options, my pick, consequences and
what each blocks, seven slices, tests, and what is unknown. Five need the human: transport (D1),
rights at spawn for display/input/names (D3, D4, D7), what the user sees when the server runs (D5),
both content lanes (D8), memory sizing (D10).

**Measured** (`apps/c/rlbench`, a widget-like scene, QEMU TCG, whole-frame present): 320x200 draw 63 ms
+ end 3.8 ms; 640x400 draw 142 ms + end 8.5 ms; 1280x800 draw 557 ms + end 20.7 ms per frame ("end" =
readback into the display format + `nimixDisplayPresent` = kernel copy + virtio-gpu transfer).
Rasterization is 94-96 % of a frame, so damage-limited compositing is the lever and extra copies are
cheap by comparison; TCG times are an emulator's, so frame-rate budgets can only be gated on KVM.

**Facts found while writing it (they shape the decisions):** every buffer costs at least one 2 MB
arena block (64 blocks in total), a channel message carries 256 bytes, the `input` topic and display
ownership are ambient authority, the dispatcher has no session code, and nothing can block (servers poll
on the 10 ms tick).

---

## 2026-11-14 — Core design principles stated by the human; first draft of `core_design.md`

**Principles (human, in dialogue):** the design dictates what is possible, fast, where things happen
and who has authority; crucial decisions are mechanisms, the rest is fill-in that must not change the
structure. Client-server by layers; servers isolated, each the single client of the hardware-facing
part it fronts, with no driver code; clients link a library that defines the protocol, a softer path
than a boundary (it hardens: ids, sequence); mechanisms are composable library code; drivers run in
userspace if it performs the same, otherwise as kernel modules, conceptually separated, with no
physical separation mechanism required; all code is useful in every model.

**Corrections I made on the way, recorded:** I first placed drivers in userspace processes as the
design, then overcorrected to "drivers stay in the kernel". The human's rule is a performance one:
placement is a measured choice per module, structure is fixed. I also over-claimed that the library
is the only path to a server and that driver fault containment is an invariant; neither holds.

**Draft:** `docs/proposals/core_design.md`: seven mechanisms (authority by handles, modules and
placement via device ports with two transports, ownership-based data movement, wait/wake, resource
charging, failure cleanup, one protocol description per service), a placement matrix, eight forbidden
things (each to become a failing test), and five questions for the human. Nothing frozen.

---

## 2026-11-14 — Alignment with the early design: the dispatcher stands; the contract is the API

After the human's structural statements, the early record was re-read (OS Interaction Model, Driver
Strategy, Dispatcher, Decision principles, Kernel residency) to see which statements were new and which
were already decided. Result: most agree. Corrections to my own recent work:

- **The dispatcher stands as designed** (human, 2026-11-14): the convergence point for QoS, authorization,
  discovery and session brokering. My V6 pick of direct brokering with a "temporary exception to
  axiom 1" is **withdrawn**; V6 depends on dispatcher Stage 2.
- **REST analogy** (human): the wire contract is the API; the library is an SDK for idiomatic code and
  hardening; a client may bypass the library but not the contract, which servers enforce and the
  dispatcher funnels. So "the library is the boundary" and "no bypass" were both wrong readings.
- **Names are addresses, tokens are authority.** I had called global names ambient authority; the
  early design gates sends with `capIpc` tokens and receives with the creator's capability. The real
  ungated shortcuts are plain `chanSend`, event topics and first-present display ownership.
- **Placement** is a measured per-module choice (Driver Strategy; residency map), which the human's
  performance rule refines; my two flip-flops on it were errors.
- **Labelled as new proposals, not derived decisions:** device ports with two transports; generated
  stubs from one contract; the render server's surface lane. Driver fault containment was rejected.
- **Still interim and contrary to axiom 1 as written:** direct kernel calls for files, display and
  input (`nimixFsRead`, display ABI, the `input` topic).

Open, awaiting the human: whether the "hardware-related server" is the device module fronted by each
domain server; whether V6's first clients are ELF test clients until the WASM host exists.

---

## 2026-11-14 — Capabilities: the Zircon/seL4 model, static separation, no revocation tree

**Human:** use the proper capabilities model from Zircon and seL4 with performance hints from
Singularity-type systems; avoid hurting performance; capabilities are an isolation and separation
mechanism deciding what apps may access (so they cannot take data from other apps, and keylogging,
viruses and the like are restricted); there is nobody to revoke dynamically; the details are mine.

**What was found first:** the existing token table (`kernel/cap/capability.nim`) is a 64-entry kernel
table of *bearer* tokens: `capCheck` never compares the caller with the owner, serials are a counter
(guessable), one right per token, and plain `chanSend`, event topics and first-present display skip it.

**Decision (proposed in `docs/proposals/capabilities.md`):** per-task handle tables (index plus
generation, rights bitmask, badge, refcounted object) as the only authority; conservation (authority is
passed and narrowed, never created); everything a program has is what it was spawned with, decided by a
static manifest policy at the launcher; the dispatcher endpoint is given at spawn, badged with the
app's identity; seL4-style badges identify callers without a pid; file access by directory scope
(Zircon namespaces); close/death/kill as the only revocation (a server cuts a client by closing its end:
peer-closed). **Rejected:** seL4's derivation tree and `Revoke`, Zircon jobs and policies, untyped
memory, a separate capability process (the check is inherent and must be in the kernel: one array
index and a rights test).

**Slices C1-C6** in the proposal, starting with the pure handle table and a before/after benchmark.
The human's policy questions (where policy lives, file scoping, how far memory isolation must go, the
shell as the one ambient authority) are in §6 of the proposal.

---

## 2026-11-14 — Roadmap v2: structure first; scaffolding is not precedent; S1 and S2 built

**Human:** pieces built early were stubs to stand on, not the idealized implementation; do not use them
as a model for later decisions. Record the understanding, show the roadmap and dependency tree with
done versus left, then work from the parts that must work one way down to the flexible ones.

**Recorded:** VISION "Structural principles"; ARCHITECTURE §0 (layers L1-L5 and a named list of ten
scaffolds with what replaces each); BACKLOG "ROADMAP v2" (dependency tree, status table, libraries that
stand on their own). Where v2 disagrees with older BACKLOG sections, v2 wins.

**Built (libraries, host-tested, also compile under the kernel's flags):**
- `ipc/handles/handle_table.nim` (S1): per-task handle tables, index plus generation, rights that only
  narrow, badges, move between tables, last-close destruction. Verified against an independent model
  over 60,000 random operations, an exhaustive forgery sweep (900,000 guessed values: only the 12
  issued handles resolve), three deliberate breakages each caught, hot path about 1 ns on the host.
- `ipc/handles/channel.nim` (S2): channel endpoint pairs, handles that move with messages, badges
  stamped from the writing handle, peer-closed, atomic failure, release of in-flight handles.

**Found by the stress test:** two channels can each hold the other's end in an unread message and
leak forever (a reference cycle), which a hostile task could use to exhaust the tables. Decision: an
unread message belongs to its sender; when the sender dies the handles in its unread messages are
released (bytes stay readable). A leak can outlive only the task that made it. Rejected: a cycle
collector (cost, complexity), forbidding sending the peer end (does not remove cycles through two
channels).

---

## 2026-11-14 — S2k-a: handles and channels in the kernel

- One `HandleSpace` and one `ChannelStore` (`kernel/handles/khandles.nim`), tables indexed by process
  slot, attached lazily; a fresh table starts at generation 1, so **a new task's first handle has a
  fixed value** (`NIMIX_BOOTSTRAP_HANDLE`, 0x10001). The spawner moves the child's bootstrap channel
  end into its table with interrupts off between creating the task and letting it run (no race).
  Convention, not a secret: it is the child's own table.
- Syscalls 41-46; their pointer arguments are in the argument table (`user_args`), and the reflection
  test enforces that. Errors are `-ord(ChResult)`; 1 is "bad handle or argument" so the gate's generic
  refusal (-1) means the same thing.
- A task's death calls `khReleasePid` first in task cleanup: handles close, in-flight handles in its
  unread messages are released (the sender-ownership rule), and peers see peer-closed.
- **Not yet done, on purpose:** the buffers table keeps its own handles (its state machine is richer
  than a rights mask: owner/borrower/reader/transit roles and the lend/seal rules). Folding it in
  (S2k-b) means a buffer handle in the generic table references a buffer object while the buffers
  store keeps the state machine; it changes the buffer syscalls' handle values and the page-rights
  path, so it gets its own step and its own tests.
- **Scaffolds untouched:** the old named `chanSend/chanRecv/capSend/chanCreate` and event topics still
  exist; S3 removes them once spawn grants make them unnecessary.

---

## 2026-11-14 — S4a: a wait that blocks on a set of handles

- `nimixWait(items, n, ticks)` waits on up to 8 channel ends (each needs the wait right) for readable or
  peer-closed, with a timeout in PIT ticks. Chosen shape: one call over a SET of handles, because a
  server must wait on all its sessions at once; a per-handle wait would force polling.
- Wake source: `channel.nim` gained a ready hook (a message queued for an end, or its peer closing);
  the kernel hook wakes tasks whose wait set contains that end. No lost wakeup: syscalls run with
  interrupts off, so a writer cannot slip between the check and the block on one CPU.
- A blocked task is not scheduled. Measured on NimixOS (TCG): timeout accurate to the tick, a
  write-wake after 799 ms of an 8 s wait, a close-wake after 400 ms.
- **Stated limit:** a woken task runs at the next scheduling point, which is still the 10 ms PIT
  tick. The latency budget (33 ms key-to-pixel) needs the sub-tick timer (V2c) or a software-triggered
  switch; neither is done. Not hidden.
- Not yet: waking from interrupts (input, devices) needs the device-port layer (K3); the old event
  topics (scaffold) are unchanged.

---

## 2026-11-14 — No wall-clock assertions in host tests

CI on PR #8 failed in `test-valgrind`: `test_handles` asserted a lookup takes under 100 ns, and under
valgrind it measures about 1000-1500 ns (1.1 ns natively). The project already gates counts, not times,
on shared CI (VISION, rendering budgets); that rule applies to unit tests too. The test now reports the
time as information and asserts only correctness. The cost argument for the handle table is structural
(one index, one generation compare, one kind compare, one rights test) and is measured on the real
target by the benchmark, not by a host unit test. The new tests were also run locally under the CI's
valgrind and ASan/UBSan configurations: clean.

---

## 2026-11-14 — S5b: batches on channels; the channel is the session ring; event server in view

- **Batches** (`nimixChanWriteBatch/ReadBatch`, syscalls 48-49): records packed as a 16-bit length plus
  bytes, up to 16 per call, bytes only (a message with handles goes alone; a batch read stops in front
  of it). The whole buffer is validated before anything is queued; if the queue fills, what fits is
  queued and the count says how many. One ready signal for the batch.
- **`nimixKernelCalls` (50):** the kernel counts each task's syscalls, so the cost model is stated and
  tested in numbers: from ring 3, ten messages read = 1 call, twelve written = 1 call.
- **Decision proposed (human to agree):** a channel with batches IS the session ring. The separate ring
  queue of the frozen buffers API (`ipc/buffers/ring.nim`) is redundant; the ownership flip at submit is
  the handle transfer that already exists. This changes the frozen API (cross-cutting): not done, only
  the additive batch operations are. Logged here and in `bulk_data.md`.
- **Not built, with the reason:** the small-buffer lane. A small buffer needs its own owner, and rights
  are enforced per 2 MB block, so two small buffers in one block cannot belong to different tasks.
  The cure is finer granularity (per-task address spaces, S8), which is the human's decision.
- **Event server (human, 2026-11-14):** in the long run wake-up and polling become a service: events
  are channel messages, a subscription is a handle, programs block with `nimixWait` or poll with
  `nimixChanStatus`, and interrupts are wait objects the server holds. ELF programs and servers use it
  like any client. Recorded as E1 in the roadmap and in `core_design.md` M4. Nothing here builds on the
  old string-named event topics.

---

## 2026-11-14 — S8 explained; a correction about region isolation

**Found while explaining S8:** `mm/user_window.nim` sets the User bit on an app's 4 MB region at spawn
and clears it at exit; only arena blocks are re-applied per context switch (`onTaskSwitch` is used by
the buffers store alone). So **regions are not isolated from each other today**: while two apps run,
each can address the other's region with a raw pointer. The file's own header says the shared space is an
interim step. My statement in `capabilities.md` that regions were enforced per task was wrong and is
corrected there. Not yet demonstrated by a test: a "snoop" program that reads another app's region (it
should fault and be killed; today it presumably succeeds) is the first thing to write.

**S8 options** (recorded for the human; VISION Q6 already resolved "per-app CR3 is the next kernel
milestone", so what is open is timing and the interim step):
- **B, switch the region's User bit per context switch** (like arena blocks): two page-directory writes
  per switch; closes the region hole now; keeps 2 MB granularity. Small and reversible.
- **A, per-task address spaces** (own page tables, 4 KB pages, shared kernel half): the real boundary;
  enables small buffers, guard pages, exact pointer checks; large kernel work; not for the SASOS model.
- **C, type-system isolation only** (SASOS): infeasible for C programs (raylib, picolibc).
**Recommendation:** B now, A as the milestone it was already planned to be.

---

## 2026-11-14 — S8 built properly: per-task address spaces; performance; SASOS

**Built (human: "do the proper way instead of temporary workarounds"):** each ring-3 task runs on its
own PML4/PDPT/PD, a copy of the kernel's tables in which only its own region, the arena blocks it holds
and the time page are user-accessible. The kernel is in every space (supervisor-only), so a syscall or
interrupt loads no new root. `mm/addr_space.nim` (pure, host-tested incl. mutations), `kernel/space/kspace.nim`
(a static pool of 16 x 12 KB, so creation cannot fail; switch hook in the PIT handler; resync after the
kernel changes its own mappings via `mm/map_generation.nim`). Spaces are created before the task exists
and destroyed with its resources. Buffer rights (`kbuffers`) are written into the owning task's tables
instead of rewriting shared ones at each switch. Virtual = physical is kept (the layout the loader, DMA
translation and pointer checks assume); decoupling is a later step the structure allows.

**Evidence:** `isolation` runs a victim and 7 attacks concurrently (read/write its region, region start,
stack, buffer, and a kernel address): each attacker is killed by a page fault before printing, the victim's
secrets are intact, a control app uses its own memory. With the old hole recreated (every space given every
region) the same test fails: attackers read the secret, overwrote it, and read the victim's ELF header.

**Performance (human's question), measured under QEMU TCG, identical procedure both ways:**
syscall 742 / 741 / 747 ns with per-task spaces vs 744 (baseline, other runs noisy) ; one compute task
2046 / 2049 / 2011 ms vs 2224 / 2141 / 2062 ms ; two at once 2873-2914 ms vs 2888-3028 ms. No measurable
difference. Why that is expected on hardware too: syscalls do not switch roots; a switch happens at most
every 10 ms tick (100 per second); the mapping is 2 MB pages, so a root reload refills a handful of TLB
entries; PCID/global pages can remove even that later. Not done: the cost would show for a design with a
root switch per message (synchronous IPC), which this one does not have: wakeups run at ticks.

**SASOS (human: can Nim's static typing do it, or does each model mix its own choices?):** The mechanisms
(handles, channels, badges, ownership) are the same in every model; what differs is how a *domain* is
enforced. Hardware domains (this step) work for everything, including C and WASM, and are the default in
all three models. A *language domain* (Singularity's software-isolated processes) is possible in principle
for code written in Nim: tasks share one space with no root reload, a syscall is a call and a message is a
move of an owned value. But Nim is not a verified-safe language: it has `ptr`, `cast`, `addr`, `emit`,
`importc`, inline assembly, unchecked arrays. It would need (1) a checker that accepts only a safe subset
(a compile-time macro that walks the typed AST and rejects those constructs and imports outside an SDK
allow-list), (2) a trusted compiler and C backend (the guarantee is only as good as Nim's code
generation), and (3) hardware domains for anything outside the subset (raylib, picolibc, WASM). So the
honest answer is both: a SASOS model that mixes language domains for checked Nim tasks with hardware
domains for foreign code, and microkernel/monolithic using hardware domains. Recorded as S8c (PROPOSED).
The structure already allows it: a task's "domain" is an abstraction over how its memory is protected.

---

## 2026-11-14 — S2k-b1: buffers ride in channel messages (and why not the full fold yet)

**Need:** the new channels could not carry a buffer, so no bulk transfer (a file read into a lent
buffer, a surface, a font) could use them. The old named channels could (`bufMsgSend`).

**Decision:** a channel message may carry *foreign flights*: typed ids of transfers that another
store owns. The buffers store keeps the real state (its in-flight table, budgets, lend/return); the
channel carries the id and calls three hooks of the owner: can-deliver (a dry run), deliver, drop.
Library: `ipc/handles/channel.nim`. Kernel: `kbufSendFlight/CancelFlight` and the three hooks in
`kernel/buffers/kbuffers.nim`, installed by `khandles`. ABI: a send-list entry has a kind (0 = a
handle of the caller's table, 1/2/3 = a buffer handle sent by move/lend/share); a read reports a kind
per handle. Buffer errors are -(20 + BufError) so they never collide with the channel's.

**Atomicity (found while designing it):** a buffer sent by move and then "cancelled" is gone, so a
write that carries buffers may not fail after the first buffer left its sender. The syscall checks the
channel, every generic handle, every buffer (`bufCanSend`), the transfer-table room and duplicates
first, and only then performs the sends; a read that cannot deliver (no handle room, no budget) leaves
the whole message queued (`bufCanDeliver`).

**A rule I had to relax:** the "unread message belongs to its sender" rule (cycle protection) dropped a
moved buffer when the sender exited before the receiver read, which the ring-3 test caught ("send a
result and exit" lost the buffer). Buffers hold no queue, so they cannot form a cycle: foreign flights
now survive their sender; the rule still applies to handles of the table.

**Not done on purpose (S2k-b2):** folding the buffers table into the one handle table. It rewrites the
frozen buffers store and ends the separate ring queue (`ring.nim`), which depend on the in-flight API;
that is the human's pending decision. Until then two handle namespaces exist (buffer handles and
table handles), each unforgeable and per task. The foreign-flight mechanism stays useful after the
fold for any object whose lifecycle lives elsewhere.


## 2026-11-14 — S8b: ownership is per 4 KB page (small buffers get their own owner)

**Need:** with 2 MB ownership blocks, a 4 KB buffer cost 2 MB of budget and arena, and two tasks could
never own neighbouring small buffers, so a small-buffer lane (cursors, messages, fonts) was impossible.

**Survey:** the per-task tables of S8 already allow any granularity; Zircon/seL4 map by page and keep
huge pages only where uniform. **Adopted that shape; built the small parts ourselves** (a bitmap
allocator and a split/merge page-table helper are ~100 lines; no library fits behind our boundaries).
Rejected: a 64 KB granule compromise (still needs the split work, gives only part of the benefit).

**Decision:**
- `ipc/buffers/arena.nim`: bitmap, `MaxBlocks` = 32768 granules; the kernel's granule is 4 KB.
- `ipc/buffers/state.nim`: `accessRuns` (sorted, disjoint, one run per buffer, strongest right) replaces
  the per-block array, which would not fit the 16 KB kernel stack at this size. `MaxBufs` 256.
- `mm/addr_space.nim`: `spaceSetPages`. A whole 2 MB step stays one huge entry (big buffers and
  surfaces cost no extra TLB entries); a partial step gets the space's own page table (one per arena
  step, inside `SpaceMem`, so no allocation can fail) and is merged back when its pages are alike.
  The kernel keeps supervisor write on every page. `SpaceMem` grew from 12 KB to ~268 KB; the pool of
  16 spaces is ~4 MB of bss.
- `kernel/buffers/kbuffers.nim`: applies only the runs that changed, then one TLB flush if anything
  did; `kbufAccessible` walks the applied runs, so pointer checks are exact to the page.

**Consequences:** a buffer of any size costs `ceil(size/4096)` pages of budget; the 32 MB budget is
unchanged in bytes. Stack/guard pages for regions use the same helper later (regions stay 2 MB steps
for now). Syscall latency is unchanged: rights are written at buffer calls and switches, only for
changed runs.


## 2026-11-15 — Human's answers on capabilities §6; session rings retired; all RAM mapped

**Policy (human: "yes to 1, 2, 3"), as recommended in `capabilities.md` §6:**
1. Policy lives in a per-app **manifest read by the launcher**, narrowable by a **system policy file**.
2. Apps get a **directory scope** (private home plus shared read-only areas), not the whole disk.
3. The **shell stays the one ambient authority** until it is a userspace program (R6); accepted and listed.
These unblock S3.

**Rings retired (human: "may retire unless we have a future use").** Survey of uses: `ipc/buffers/ring.nim`
was used only by its own test; the frozen API held stubs that return `beNotImplemented`; bridge files
mention it in comments. Its ideas live on in the channel: staged writes plus one kernel call are
`ChanWriteBatch/ReadBatch`, inline payloads are channel messages, the ownership flip is a buffer in a
message. Removed: `ring.nim`, `test_buffers_ring`, the ring stubs and `RingEnd` in the frozen API
(`ipc/buffers.nim`, `types.nim`). **Kept on purpose:** `ipc/mpsc_ring` (a generic lock-free queue, the
likely base for SMP and for a future shared-memory fast path) and `RingSlot` (the 256-byte message-slot
layout). `ring.nim` stays in git history. Rejected alternative: keep it as dead code "just in case".
S2k-b2 (fold the buffers table into the handle table) is therefore unblocked.

**All RAM is mapped for the kernel.** The per-task page tables added ~4 MB of bss; the free RAM between
the kernel image and the app regions (32 MB) shrank, the frame allocator then handed out frames above
226 MB, which the boot map never covered, and the kernel faulted at boot in `getOrCreateTable`. Fixed in
`initMemoryWindows`: the rest of RAM (up to the 1 GB the boot tables span) is identity-mapped,
supervisor-only, 2 MB pages. A latent bug any kernel growth would have hit.


## 2026-11-15 — S3a: spawn is a syscall guarded by a process handle; policy is two small files

**Need:** the capability model says a program's world is what it is given and that starting programs is a
right, not an ambient power. Until now only the in-kernel shell could start programs, and it could give a
child one test handle.

**Survey:** Zircon `process_start` (the child gets the handles passed in; no ambient namespace), seL4's
initial-task rule, Singularity manifests (declared needs, resolved once). **Adopted all three shapes.** Built
ourselves (small): rejected a general "launcher server" as a first step, because the mechanism it needs is
this syscall, and the server is then ordinary user code.

**Decision:**
- `spawn(launcher, path, args, req)` (syscall 51). `launcher` is a handle to a process object with the spawn
  right (`okProcess`/`rtSpawn`). `req` lists up to 8 handles: each is MOVED from the spawner's table, must be
  transferable, may only be narrowed, may be listed once. All checks run before anything is created, so a
  refusal changes nothing. The i-th handle arrives as `NIMIX_BOOTSTRAP_HANDLE + i`. Errors: -1 bad
  handle/argument, -30 no file, -31 not loadable, -32 no region/task, -33 busy.
- The loader moved out of the shell into `kernel/process/launcher.nim`; the shell and the syscall share it.
  The syscall reads the image into its own 512 KB buffer (no race with the shell's).
- Policy is data: `NAME.mf` (`grant <name>` lines, what the app asks for) and `system.pol` (`allow <name>`
  lines, what the machine permits). The launcher grants the intersection. An invalid file grants nothing (a
  typo can only remove authority); a missing manifest means nothing; a missing policy means nothing allowed.
  Library `launch/manifest.nim` is pure and host-tested. Names are a closed set (spawn, dispatcher, display,
  input, files, net); only `spawn` has an object today, the rest are reported and skipped until their
  objects exist (K2, K3, C5).
- The shell remains the one ambient authority (human's answer 3) and holds the root process handle; policy
  grants a narrowed duplicate (spawn only, no further delegation).

**Not done (S3b):** removing chanSend, event topics and the first-present display race. They are replaced by
handles that do not exist yet (dispatcher endpoint, display/input ports).


## 2026-11-15 — AGENTS.md revised after the first long run (backup: docs/archive/AGENTS.v1-2026-11-15.md)

**Why:** the human asked what we had learned about the process. Evidence from ~60 commits of work:
the protocol said nothing about what "done" is (a bare `make` hung on an interactive QEMU; overlapping
background test runs reported each other's results; tests were repeatedly blamed on the kernel when their own
assumptions were wrong; a 4 MB static addition starved boot memory unnoticed); the files it told every
session to "read in full" had grown to ~3,700 lines (HANDOFF alone 460 lines though it is defined as one
paragraph); repository facts (default branch `master`, safe make targets) were rediscovered more than once;
the human's principles and answers lived only in conversation until copied.

**Changed:** ORIENT reads by size class (headings for DECISIONS); modes announced on change, not every turn;
new modes VERIFY (the gate, with its rules), DIAGNOSE and CLOSE; the layer ladder (pure library, kernel glue,
attacking test) written down as the real EXECUTE recipe; SURVEY proportional to size; rules for capturing
principles and answers verbatim, for scaffolding-is-not-precedent, for static-memory budgets, for push/merge
discipline; STATE.md carries Repository facts and an Awaiting-human list; HANDOFF is rewritten, not appended.
**Not changed:** the Hard rules' core, SPAWN, the dialogue-over-approval stance. **Open for the human:** whether
SPAWN as a separate-project mode still earns its place (it was used once, for buffers; in-tree pure libraries
behind frozen APIs have done the same job at lower cost).

**Follow-up (same day, human: "change it as you see fit, I'll see if it's an improvement"):** SPAWN now defaults to an in-tree module behind a frozen API; a separate sub-project only for a module with its own lifecycle. Added a Process log (STATE.md) with five counts so the experiment can be judged; the previous AGENTS.md stays in `docs/archive/` for reverting.

**Human's standing request (2026-11-15):** questions are simple, with concrete examples, the sides weighed with pros, cons and implications. Written into AGENTS.md (Working with the human) as a five-part template.

**Human's standing request (2026-11-15):** keep the whole picture in view: what is easy, what is involved, where we are lacking, where to focus, every time. Written into AGENTS.md as the STEP BACK mode (at ORIENT, CLOSE and after each task) and into STATE.md as "The picture".

**Human's standing direction (2026-11-15):** the human decides the focus and which result they want to see first (a visible result often sharpens the product vision). STEP BACK gains a fourth part, a menu of demo-able results; once a focus is chosen I do every leaf it needs that I can do alone and bring only the decisions it needs. Written into AGENTS.md and STATE.md.

**Human's engineering principles (2026-11-15):** features work by design, not by meticulous edge-case handling; the compiler should tell us about a missing case; more static checking and assertions so we can grow without latent bugs or weird states; easy maintenance, fast debugging, quick pinpointing of where and when a bug occurs; breadth-first (full vision designed up front, leaf details later), every stage backed by unit tests. Recorded in VISION.md (Engineering principles), AGENTS.md (How we build: seven rules), STATE.md (a static-checking audit leaf; a sixth Process-log count).

## 2026-11-15 — Result (a) and the first static-checking pass

The 39-test device suite passes on all three kernel models (monolithic, microkernel, SASOS): the newest work (per-task spaces, handles, spawn, page-granular buffers) is not monolithic-only. Audit of the foundation code: `abiHandleDup` and the DHCP state machine ended in catch-all `else` over enums (now exhaustive, so a new value is a compile error there); four silent `discard`s of results that guard isolation or the handle table (`spaceSetPages` opening/closing arena runs, `hsAttach`) are now `doAssert`s with messages naming the broken rule. The remaining `case ... else` in the foundation code are over chars, strings or raw integers, where an open-ended branch is right.


## 2026-11-16 — K3 device ports: the human chose Option 2 (typed port)

**Asked (2026-11-16):** what shape should a device port take — Option 1 a bare channel with a documented
message format, Option 2 a typed port (a fixed enum of operations, exhaustive handling, one definition carried
by a channel or by a direct call), or Option 3 exclusive handles over today's syscalls only.
**Answered (human, 2026-11-16): "Yes option 2".** Input is the first device (my pick, unopposed).
**Consequences taken on:** a thin typed layer over the channel; the same test body must run over both
transports; the pattern is what K1 (contract/IDL) will later generate.

## 2026-11-17 — Asked: are access rights the intersection of user and app tokens?

Human asked (2026-11-17) whether rights are an intersection of user tokens and app capability tokens, preferring something more streamlined than Unix users. Answer given: there are no tokens apart from handles; today the effective grant is app manifest ∩ system policy, computed once at launch; a user would be a third policy list plus a home directory scope in the launcher (Option A), not a kernel identity. Options B (Unix users) and C (runtime double check) rejected as heavier and ambient. Awaiting the human on whether multiple users exist at all; default: none.


## 2026-11-17 — K3 layer 1 built: typed device ports (ipc/ports)

**Survey (proportionate; it is our boundary):** Zircon FIDL protocols + channels, seL4 CAmkES interfaces and badged
endpoints, Genode session RPC interfaces, Singularity channel contracts all give one thing: a closed, typed
operation set carried by a message pipe, with exclusivity decided at bind time. **Adapted the shape**; built it small
(~350 lines) because nothing could be adopted behind our handle/channel/buffer boundaries (each prior art brings its
own IPC and object model). Rejected: a hand-rolled bare-channel format (Option 1, no compiler help), and handles over
today's syscalls only (Option 3, never proves two placements).

**Built:** `ipc/ports/{port,input_port,link}.nim`, `tests/test_ports.nim` (wire form, hostile bytes, every input event
kind, exclusive binding incl. duplicate/transfer/death, ONE scenario run over BOTH transports, garbage counted, a
vanished device module reported). ASan/UBSan clean.

**Corrected while building (wrong first design):** events were dropped OLDEST in the direct transport but NEWEST over
a full channel, and the client could not tell. Now one rule: the newest is lost and the device sends an in-band
`Lost{count}`. The compiler also caught the test's missing `ikLost` case the moment the enum grew: the exhaustive-case
rule did its job.

**Not yet:** kernel glue, the real input device, the ring-3 attack test (docs/proposals/device_ports.md, next layers).


## 2026-11-17 — K3 layers 2-4: the keyboard goes through a typed port; the global `input` topic is gone

**Result (b) delivered:** keys (and mouse, tablet, wheel) reach only the program that was given the input port.
Evidence: `keyboard-isolation` (ring 3): a keylogger with no grant tries an input port among its handles,
guessed handle values (read and wait) and every old global topic, and sees nothing; the legitimate client,
granted the port by its manifest, receives key/motion/wheel events; a second program that asks for the port
while the first holds it is refused; when the holder exits the console takes the port back. The real
keyboard/mouse/tablet tests (`keys-*`, `mouse-*`, `input`, `pointer`) pass through the port.

**Decisions made while building (inside the accepted K3 design, reversible):**
- **Transport:** the input device module is in the kernel, so its port is the DIRECT transport; the driver's IRQ
  handler decodes evdev (`input/evdev_decode.nim`, pure, host-tested) and pushes typed events into the holder's ring.
- **Two syscalls for every port**, in wire form (`PortCall` 52, `PortEvent` 53), plus a reserved *describe*
  request every port answers, so a program finds its port by asking its handles (`nimix_find_port`) instead of
  assuming an index. `nimixWait` accepts a port handle (wake key = the port); an IRQ-fed event wakes the waiter.
- **One holder, moved not copied:** the launcher moves the console's handle to a program whose manifest says
  `grant input` (rights read/write/wait; NOT transfer, so it cannot be passed on). The port cannot be
  duplicated. When the holder dies, the last close frees the port and resets the queue (the next holder never
  sees the last one's unread events); the console takes it back at its next poll. The console is an ordinary
  client holding an ordinary handle, not a special case.
- **Events are lossy by rule, loudly:** newest lost, in-band `Lost{count}` (see K3 layer 1). Consumers reset held
  modifiers on Lost rather than guess.
- **Typed key action** (`kaUp/kaDown/kaRepeat`), button codes as evdev codes: both consumers (the shell's keymap
  and the raylib platform) needed exactly (code, value 0/1/2), so that is the typed shape.
- **Found by asking "what else publishes input?":** the legacy PS/2 keyboard and mouse drivers also published raw
  scancodes on global topics (`key.down`, `mouse.move`, `mouse.click`). They now call a hook (nil = dropped); PS/2
  input reaches nobody until it is routed into the port (leaf R3b: set-1 scancode to evdev code). Nobody used
  those topics (the console reads virtio only). **A source-scan guard** (`tests/test_no_ambient_input.nim`,
  mutation-checked, requires >100 files scanned) fails if any code publishes input on a global topic again.
  First version of that guard scanned nothing (wrong relative path): it passed vacuously; fixed by anchoring to the
  source file and asserting it really scanned.

**What is NOT done:** a focus model. Only one program holds the port at a time, so two programs cannot both
receive keys, and the console gets none while a program holds it; routing keys to the focused window among
several is the window/render server's job (V6). The describe probe scans 8 handles. The C-side decoder in
`libnimix/nimix_input.h` mirrors the Nim layout by hand (host-tested with hand-built bytes); K1 (contract/IDL)
is what will generate both from one description.

**Static memory:** kports adds one 16-slot event ring of 256-byte messages (~4 KB) plus small state: negligible
against the low-memory budget (the kernel image ends near 29 MB; regions start at 32 MB).


## 2026-11-17 — Human's standing rule: never assume an implicit decision

**Human (2026-11-15/17):** "Never assume an implicit decision. When you need a ruling, if I don't answer, leave
the resolution for later, when I take time to consider it properly. In the meantime do all tasks you know and are
confident about, that aren't dependent on that decision."
**Written into** AGENTS.md (Working with the human; question template item 5 now says what stays blocked, not what
default I would use). **Consequence for earlier questions:** the "if you don't answer, I do X" lines I wrote in
earlier questions (K3, users, result order) were not decisions and are not treated as such; STATE's Awaiting list now
records, per question, what it BLOCKS, and my recommendation is labelled "NOT a decision". Nothing built so far
depended on an unanswered question (K3 was answered "Yes option 2" before I built it).


## 2026-11-17 — Human on screen capture and identity: "it's just a set of cap tokens"

**Asked (2026-11-17):** who may capture the whole screen (options A compositor-held + user chord, B manifest grant
`screenshot`, C = B + per-use trusted prompt), and does a "user" identity exist. **Human replied (verbatim):**
"Wrt screen tokens: exactly, instead of the user identify, it's just a set of cap tokens".
**Taken as a ruling on exactly this and no more:** no user identity concept; the user's authority is a set of
capability tokens. **Still OPEN (not assumed):** which of A/B/C is the mechanism for capture; whether the launcher
keeps a per-user grant list (the earlier "Users" question's Option A/B/C, now narrowed: Option B, Unix-style
users, is ruled out by this answer; A vs "no user policy at all" remains); whether more than one person uses a
machine. Both stay on the Awaiting list with this narrowing.

**Also (2026-11-17), process:** the human opened PR #13 (open, head 61734ec at the time) for the work after PR #12
merged and offered: keep adding to it, or merge now and restart clean. Left to the human; meanwhile pushes to the
session branch update PR #13, and I do not merge.


## 2026-11-17 — Human's rulings: screen capture = Option A; users are a token set; number of people OPEN

**Asked:** capture mechanism A/B/C. **Answered (human, verbatim): "Yes, option A."** So: the capture right is held
only by the compositor/render server; the user triggers a whole-screen capture with a key chord that only the holder
of the input port sees; the result is handed to the app the user chooses as a read-only sealed buffer; an app may
always capture its own window (it owns that buffer). There is NO manifest name for whole-screen capture (that
would be Option B), so apps cannot be granted it. Built when the render server (V6) exists; nothing to build now.
**Also answered:** "Users are a token set" (no identity). **"number of people: to be decided"** stays OPEN on
STATE's list (it decides whether the launcher keeps a per-user token list). **New principle (VISION):** "Should have
foolish user constrained from messing up system, but otherwise keep it simple": a person's token set never contains
the system's own authority, so a careless user can damage only their own things.
**Process (human):** the never-assume rule commit was made on a branch a PR had already been made from; do not let it
get lost. Checked 2026-11-17: the commit (61734ec) is on the session branch and in open PR #13; it is NOT in
`master` until PR #13 merges. Nothing was lost; if the PR is merged the rule lands with it.
**Correction of my own mistake:** I listed "the display port" as work I could do alone. It depends on D3 (who may own
the display, docs/proposals/render_server_v6.md), which the human has not ruled; it is an ABI change to display
v1/v2. Moved to the Awaiting list as a question and removed from the independent leaves.


## 2026-11-17 — D3 answered: the display is a device port, handle-only (Option A)

**Asked (2026-11-17):** who may own the display; A = handle only (strict), B = handle plus a direct-mode fallback.
**Answered (human, verbatim): "Sure, go with A."** Recorded as: only a program granted the display port can draw;
no direct-mode fallback; every graphical app needs `grant display`.

**Built (K3 pattern, second device; typed port, Option 2):**
- `ipc/ports/display_port.nim`: ops info/modes/setMode/present as typed payloads; no operation reads the screen back
  (capture stays the compositor's right, decided Option A earlier today).
- `kernel/display/display.nim`: the display device module is a handler behind the port (exhaustive `case` over the
  ops); the pointer-checking code is gone because no user pointer reaches it. The module installs itself with
  `kportInstallModule` (hook inversion, so `kports` does not import the display).
- `kernel/ports/kports.nim` generalized to several ports (per-kind link, module, console handle); a port's
  `onReleased` hook hands the screen back to the console when the holder closes the handle or dies.
- Launcher: `grant display` MOVES the console's display handle to the program (rights read/write/wait, not transfer).
  If another program holds it the grant is refused and logged ("display: held by another program").
- **Syscalls 37-40 retired**, not renumbered: the numbers stay reserved and refuse with -1 (`scRetired37..40`, one
  shared refusing vtable entry), so existing numbering and anything that hard-codes it stay valid. The C functions
  `nimixDisplayInfo/Present/Modes/SetMode` now live in `libnimix/nimix_display.h` over the port (same signatures,
  old return codes; -4 = this program holds no display port).
- Manifests: `gfxtest`, `rldemo`, `rlbench` grant display; `rlkeys`, `rlmouse` grant display and input;
  `system.pol` allows display.
- `overlay` (no manifest) is the attacker: it tries info/modes/setMode/present (with a buffer it owns) and raw port
  calls on guessed handles; all refused (`display-isolation`).

**Cost of the ABI change:** gfxtest's four "hostile pointer" checks ("request pointing into the kernel", ...) were
removed: they tested kernel-side validation of user pointers that the display no longer has; the generic gate
check on `portCall` buffers covers the same ground (user_args specs 52/53, abifuzz portCall/portEvent lines).

**Still open (human):** screen capture is decided (A) but built with the render server; number of people; K1.


## 2026-11-17 — Human on the number of people: desktop OS, one at a time, switchable

**Asked:** does more than one person use a machine (did I mean several open sessions at once?). **Answered (human,
verbatim):** "Num of users: do u mean at the same time a few open sessions? I think desktop os, single user working at
a time, but can switch or login and out as different user."
**Taken as a ruling on exactly this:** several users exist on a machine (so the launcher keeps a per-user token set:
manifest ∩ system policy ∩ the active user's tokens); only ONE session is active at a time; a user can switch or log
in and out. A "user" is still only a token set, no kernel identity. **Not assumed (new questions, on STATE's list):**
what happens to the previous user's running programs on a switch; what proves who logs in (nothing, a password, a
device); where a user's token set and home scope are stored and who may change them (the "foolish user" principle says
a user can never hold the system's own authority).


## 2026-11-17 — User switching: the human adds Option D; the question stays OPEN

**Human (verbatim):** "There could be option D with persistent state os, so close but can resume. Leave as undecided. I
guess we have plenty of other items that are unrelated and aren't waiting on this decision."
**Recorded:** Option D = a persistent-state OS: closing a session saves its state and it can be resumed later (not kept
running, not frozen in memory). Options now: A end them, B keep running sealed, C freeze, D save and resume. **Undecided,
as instructed.** Nothing is built on any of them; the work that does not depend on it continues.


## 2026-11-17 — Stack guard page: every app region reserves its top 1 MB for the stack

**Need:** the stack started at the very end of the 4 MB region and the heap's limit was the region's very end, so a
deep recursion could silently overwrite the heap or the program image, and the heap could even hand out the stack's
memory. A bug like that shows up far from its cause (against "fast debugging, quick pinpointing").
**Built (independent leaf, local to mm/ and kernel/space):** `UserStackReserve` = 1 MB at the top of each region; the
heap limit stops below it; the page at the bottom of the reserve is a guard (`spaceGuardPage`: the 2 MB step holding it
is split into a page table; that page is present for the kernel, closed to ring 3; one guard per space). An overflow is
now a page fault at a known address; the program is killed with the usual report. Static memory: +8 KB per address
space (one page table and a flag; 16 spaces = 128 KB of bss); the kernel image still ends near 29 MB.
**Evidence:** `test_addr_space` (guard closed, neighbours open, other spaces and the master untouched), `test_sip_heap`
(the heap ends where the reserve begins), ring 3: `stackbomb ok` (about 400 KB of stack runs normally) and `stackbomb
bomb` (endless recursion killed by a page fault, kernel and shell fine).
**It also caught a test of mine:** `isotest` planted its secret at offset 3 MB of the region, assumed to be unused heap;
that is exactly where the reserve (and guard) now begins, so the program faulted. The offset moved to 2 MB (heap area).
**Consequence to know:** a program that needs more than about 1 MB of stack now faults instead of silently working;
raising `UserStackReserve` is a one-constant change.


## 2026-11-18 — CI parity check: sanitizers and valgrind over ALL host tests are clean

CI runs `test-asan`, `test-valgrind`, `test-arc`, `test-wasm` and `test-v2` in addition to the four targets in the local
gate. After adding the ports, evdev decoder, manifest, guard-page and display tests, ran the first four locally on head
50fef08: all exit 0 ("ASan/UBSan: clean", "valgrind: clean", ARC and WASM suites pass). `test-v2` cannot run here
(meson missing); the two new C header tests (`test_input.c`, `test_display.c`) were run directly with gcc. AGENTS.md
VERIFY now says when to run these.

## 2026-11-18 — K1 asked in full (no answer yet; OPEN)

Asked the human for the contract mechanism with three options (Nim types as the contract plus a generator for the C mirror and vectors; a separate schema language with its own generator; hand-written with shared test vectors). Evidence used: the input and display ports each exist twice by hand (`ipc/ports/*_port.nim` and `libnimix/nimix_*.h`), the dispatcher's two-field MsgPack message needs a 47-line strict decoder, and the draw protocol is hand-encoded in `bridge/`. Also surfaced a vision-level tension (VISION says control plane = MsgPack; the ports use packed binary records) as the NEXT question. Nothing is built on either; K2 stays blocked on K1.

**Human on my writing (2026-11-18):** "You speak strangely. Talk directly like a human being. Which handwritten, what is we lived this? Too vague, be plain." Added to AGENTS.md (question template): write plainly, name the real file and line, show the actual code or numbers. The K1 question was re-explained with the real code.


## 2026-11-18 — K1 answered: Nim types are the contract (option 1), kept simple

**Asked:** how a service's messages are written once (1 Nim types as the contract, a small tool generates the C side
and test vectors; 2 a separate schema language; 3 hand-written both sides with shared vectors).
**Answered (human, verbatim): "Contract option 1. Shouldn't grow to schema, keep simple machinary"** (machinery).
**So:** the Nim wire types (the packed payload objects and the op/kind enums) are the single source; a small generator
writes `libnimix/nimix_contract.h` (C structs with the same fields and size checks, plus the op and kind numbers) and a
file of test vectors (sample messages as hex, produced by the real Nim encoders); a host test fails if either generated
file is stale. No schema language, no separate description files, no versioning framework: if a need seems to call for
one, it comes back as a question. **Still open:** control-plane wire format (MsgPack vs the packed records); K2 is
unblocked once the generator exists.


## 2026-11-18 — K1 built: the port contract is the Nim types; a small generator writes the C side

**Built (human: option 1, "keep simple machinery"):**
- `ipc/ports/contract.nim`: reads the Nim wire types (`KeyWire`, `MotionWire`, `PresentWire`, ...) and enums with the
  compiler (`fieldPairs`, `sizeof`, `ord`) and writes `libnimix/nimix_contract.h`: constants, enum values and packed C
  structs, each with a `_Static_assert` on its size. A field type with no C mapping is a compile error. It also writes
  `tests/libnimix/port_vectors.txt`: sample messages produced by the REAL Nim encoders, as hex.
- `tools/gen_contract.nim` + `make gen-contract` write the two files. `tests/test_contract.nim` fails, and says how to fix
  it, when either checked-in file is stale (mutation-checked: adding a field to `KeyWire` without regenerating fails it).
- `libnimix/nimix_input.h`, `nimix_display.h`, `nimix_port.h` no longer retype any layout or number: they copy payloads into
  the generated structs and use the generated enum values. `tests/libnimix/test_input.c` and `test_display.c` read the
  vectors: every event line must decode to its fields, every request line must be exactly the bytes the C library sends.
**What it deliberately is not:** no schema language, no description files, no versioning. Adding a message means writing
its Nim type and adding it to the lists at the bottom of `contract.nim`.
**Scope so far:** the input and display ports. Other hand-mirrored layouts (the spawn request, the channel structs) can join
the same lists later; that is not done yet.
**Unblocks:** K2 (dispatcher stage 2) for what depends on message definitions. **Still open (human):** the control-plane
wire format (MsgPack vs the packed records).


## 2026-11-24 — Control-plane wire format: the human's rule, and what is still open

**Asked (2026-11-18):** MsgPack (VISION) or the packed binary records the ports use. **Answered (human, verbatim):**
"Msgpack unless current format is faster or vastly simpler".
**This is a rule, not a per-case answer.** MsgPack is the default; the packed records are allowed only where they are
measurably faster or vastly simpler. What I can say from the code, without running anything: (1) `pack()` returns a Lua-style
heap string, so a MsgPack message cannot be built in an interrupt handler, where the input events are made; the packed
records need no allocation. (2) `servers/dispatch/dispatch_wire.nim` is 47 lines of hand-written strict decoder for ONE
two-field message, because `unpack` asserts (a fatal defect under `--panics:on`) on malformed input; the packed side has a
strict, non-raising `fromWire` and generated structs (no hand-written decoder per message). What I wanted to measure and
could not (see below): speed and size on the same three messages.
**Not decided:** which messages use which. My reading of the rule, offered for the human to confirm, not assumed: device
ports (input events, display present: hot, in interrupt context, no allocation allowed) stay packed; service-level control
messages (dispatcher sessions, file/render/network requests: rare, worth inspecting) are MsgPack.

**Environment note (2026-11-24):** the container was recreated: `/opt/nimtc` (Nim), QEMU, grub-mkrescue, mtools and meson are
gone (only gcc, python3 and valgrind remain). I reinstalled Nim 2.2.4 from nim-lang.org; the QEMU-based gate cannot run until
the others are reinstalled (GitHub returns 403 from here; raw.githubusercontent.com works).
**Blocked:** a command that downloaded the MsgPack library (a single stdlib-only file, v0.4.4, from raw.githubusercontent.com
into the scratchpad) and compiled and ran a micro-benchmark against it was refused by the auto-mode permission check. Not retried.


## 2026-11-24 — Wire format: MsgPack is the default; exceptions only for need; a formal known type preferred

**Human (verbatim), clarifying the earlier rule:** "I only meant if msgpack will be the format. If we need faster or no alloc etc
for certain events or transmission we can use something else, but I prefer a formal known type".
**Taken as settled:** (1) MsgPack is the standard format for control-plane messages. (2) Service-level messages (the dispatcher's
requests and sessions, and later the file, render and network services) have no speed or allocation need, so they use MsgPack, as
the dispatcher already does. K2's message definitions are therefore unblocked. (3) Another format is allowed only where there is a
real need (speed, no allocation), and then a formal, known format is preferred over a home-made one.
**NOT settled (asked next, one question):** the device ports (input events made in an interrupt handler, display present) currently
use our own packed binary records. Those are the "something else" the human allowed, but they are not a formal known type.
Options: keep them as an documented exception, encode them as MsgPack without heap allocation, or use FlatBuffers. Left open.


## 2026-11-24 — Device-port encoding answered: keep our fixed record format

**Asked:** keyboard, mouse and screen messages: keep our own fixed byte layout (option 1), MsgPack without allocation (2), or FlatBuffers (3).
**Answered (human, verbatim): "No need, keep the current home-made format"** (to the offer to switch; pick = option 1).
**So, the rule for wire formats is now:** services (the dispatcher, file, render, network) use MsgPack; the device ports (input,
display) keep their fixed packed records, generated for C from the Nim types by the K1 tool. The reason, for the record: those
messages are made inside interrupt handlers where nothing may allocate memory, and a fixed layout needs no encoding step.
Nothing to rebuild. A future port that is not hot and not in interrupt context should start from MsgPack, not from a new
home-made layout (the human's preference for a formal known type stands as the default; this is the named exception).


## 2026-12-01 — K2 dispatcher Stage 2: built (pure library, launcher registration, ring-3 dispatcher, attacking test)

**Asked by the human:** "Do k2" (after the wire-format answers of 2026-11-24). The design calls below are mine, inside K2's own
boundary, and each is reversible; they are listed so the human can overrule any of them.

**What exists now.**
- `servers/dispatch/dispatch2.nim` (pure, no kernel): who may talk to which service, request/reply matching, QoS limits, sessions.
  Messages are MsgPack arrays, strictly decoded by `mp_strict.nim` (no allocation, a deviation is a value; the Stage 1 finding that
  msgpack4nim `assert`s on bad shapes still stands, so untrusted bytes never go through it; tests cross-check both directions).
- `servers/dispatch/dispatch_reg.nim`: the launcher's introduction message to the dispatcher.
- `servers/dispatch/dispatch_server_elf.nim`: the dispatcher as a ring-3 program over handles (rewritten; no CPS, no names, no topics).
- `kernel/process/launcher.nim`: grants `dispatcher` (client), `serve-files`, `serve-net` (servers) make a channel pair, announce one
  end to the dispatcher over the registration channel and move the other end to the program. `launch/manifest.nim` gained
  `serve-files`, `serve-net`. `system.pol` allows `dispatcher`, `serve-files`, `serve-net`.
- ABI: `nimixWait` now covers up to 32 handles (was 8); the dispatcher waits on its registration channel plus up to 16 clients and 4 servers.
- Tests: `tests/test_dispatch2.nim` (codec, every guarantee, hostile client and server, truncation/corruption sweep of a good message,
  random-sequence model with the invariants after every step; 11 source mutations each killed); `dispatchtest` shell command and
  `test_dispatcher` in `tests/qemu_devices.py` (a file server, a hostile network server flooding forged answers and session closes, a
  client that cheats). The QEMU test was mutation-checked too: removing the "answer must come from the server the request went to" check
  fails it (the first version of the hostile server did not fail it: its guesses never reached live ids; it now walks generations 1..6).

**The design calls (mine; reversible).**
1. *Identity is the handle a message arrives on.* No pid, no name, no field in the bytes says who a peer is. The Stage 1 message carried
   a caller-supplied `pid`; it is gone. The launcher is the only party that can introduce a peer.
2. *Access = the manifest.* A client's allowed services are what its manifest asked for and the policy allowed: `files` -> the file
   service, `net` -> the network service (the names were reserved before; they now mean "may open this service through the dispatcher").
   The program also needs `dispatcher` to get an endpoint at all.
3. *Urgency ceiling is `normal` for every client for now.* A client may ask for any class; it gets no more urgency than its ceiling
   (counted as `clamped`). Nothing yet lets a manifest ask for more, so `realtime` and `interactive` are unreachable until an audio or
   render server needs them. This is policy: **question for the human, not blocking** (what should earn a higher ceiling, and who says so?).
4. *Quotas:* 16 live requests and 4 sessions per client; 8 requests in flight per service; one queue per service, so a stuck server
   blocks only its own clients (a single shared queue would have let one stuck server block everyone). Full queues and tables answer
   `busy`/`too many` loudly. Stage 1 discarded the result of `pqPush`, so a full queue silently lost requests; that is fixed by design here.
5. *Every accepted request gets exactly one reply* (the answer, or timeout, or "unavailable" when the server dies). A client that dies
   gets none and its requests are dropped; its unsent replies are purged so a reused client id cannot inherit them.
6. *Sessions:* the dispatcher makes the channel pair and moves one end to each side (the client end rides in the `Opened` reply, the
   server end in `SessionOpen`); the server sees the client's id + 1 as the badge on every message. After that traffic does not pass
   through the dispatcher. **Not built:** revoking a session the dispatcher has already handed out (the dispatcher keeps no handle to it).
   A seam; the session ends when either side closes.
7. *Time* comes from the TSC page the kernel already publishes (`nimix_time.nanoTime`); no syscall was added.

**Rejected.** (a) Keeping Stage 1's CPS actor: the Stage 2 state machine has no suspension points, and the actor's only user was the
dispatcher; (b) badges as client ids, assigned by the launcher: the dispatcher must allocate ids, and the launcher cannot ask it, so
identity became "which handle"; (c) one queue for all services (head-of-line blocking); (d) a schema language for the messages
(human: keep the machinery simple; the messages are six MsgPack arrays documented in `dispatch2.nim`'s header).
**SURVEY line:** built; the pieces are small (~460 lines state machine, ~120 codec) and sit behind our own interface; no mature
dispatcher fits a handle-and-badge capability kernel. MsgPack is the format by the human's ruling.

**Budgets.** Kernel static memory: one `Handle` in the launcher and the wait tables going from 8 to 32 entries per task (HsMaxTasks x 24 x 4
bytes). The dispatcher's own tables (about 130 KB: output queue, 128 request slots, four queues) live in its app region, not the kernel image.

**Not done (listed so nothing pretends):** the real file server (`servers/fs`) still speaks the old named-channel protocol and no
program uses it through the dispatcher yet (V2); no C client header (the contract generator of K1 should mirror the six messages when a
C program needs them); no per-manifest urgency ceiling; no session revoke; the Stage 1 files are retired in the next entry.

**Stage 1 retired in the same change:** `dispatch_logic.nim`, `dispatch_wire.nim`, `dispatch_kmod.nim`, `tests/test_dispatch_logic.nim` and the
app-side `nimixos/ipc.nim` + `wire_types.nim` (the `pid`-in-the-message protocol) are deleted: nothing used them and one of them was the
forgeable-identity design. The actor primitive (`runtime/actor.nim`, `ipc/mailbox.nim`) stays with its own tests. `make bench-arc` now measures
the Stage 2 round trip (Call in, Request out, Answer in, Reply out): about 400 ns per request on this machine, the same cost class as Stage 1's
377 ns for one leg, with the strict decoding and all access, quota and correlation checks included. `chantest` was adjusted for the wait limit
(its "too many handles" case now uses 33).


## 2026-12-01 — AGENTS.md process experiment: verdict

**Human (verbatim), answering the Awaiting item "judge the AGENTS.md revision from the Process log":** "verdict is good".
**Taken as:** keep the 2026-11-15 revision; the item leaves the Awaiting list. The same message said "Do k2" (done, see the K2 entry)
and "later on user decisions, u can do the demo": the user-switching questions stay OPEN, and I take the demo (a visible result) next.

## 2026-12-24 — Roadmap rewritten; correcting the record on goal 6 and the disk timeout

**Asked by the human:** organize vision, roadmap, task lists, dependency graph, milestones and impact, assess the current state, and
explain the next dozen tasks. Result: `ROADMAP.md` (the June version is archived). The order and the milestones are my proposal.
**Correction 1.** The unchecked file calls were listed only as scaffolding to replace later. In fact they undo the grants: the launcher reads
`system.pol` and `NAME.mf` from the disk any program can write. Probe: a program started with `grants: none` wrote both files and was
started the second time with `grants: spawn display input`.
**Correction 2.** The virtio-blk timeout was recorded as "a program silently fails to load". It is worse: the queue stays one completion
behind, so every later request fails until reboot. Probe: QMP throttle to 1 request/s, read, unthrottle, read again: `status=255`.
**Order.** Both go first. Files come before windows by choice, not because the render server technically needs them.

## 2026-12-24 — Human's ruling: file access is by user approval, remembered until revoked

**Asked:** what may a program granted `files` touch: A its own folder, B everything except system files, C the folders its manifest names.
**Human (verbatim):** "Since this os specializes safety, we go with user approvals (that are remembered until revoked)".
**So:** none of the three; the user decides, per program, when it asks. This replaces two earlier lines: "no privilege prompts"
(VISION, 2026-11-17) and, for files, "authority fixed at spawn, no revocation".
**What follows from it (not choices):** the prompt belongs to the system, since a prompt a program can draw or answer is worthless;
approvals belong to the active user's token set; system files are never offered (the foolish-user rule); a revoke must reach a running
program, so the dispatcher needs to be able to revoke a session (left out of K2).
**Still OPEN:** what one approval covers (file, folder, or the user picks); whether a "no" is remembered; whether approvals extend to the
other grants (screen, keyboard, network). Nothing is built on any of these.

## 2026-12-24 — Two defects fixed: self-given grants, and the disk that stayed broken

**Self-given grants.** `abiFsWrite` now refuses programs, manifests and policy (`fs/protected_names.nim`, pure, host-tested). It is a
filter on names, so it must read a path exactly as FatFs does (both separators, trailing dots, spaces and separators, control characters
that end a path, 8.3 aliases). On the old kernel the test program got through with spellings a plain comparison would miss. A stopgap:
the file syscalls do not know the caller, and reads stay open, until files move behind the file server.
**The disk.** The wait is now 5 s of time instead of 5,000,000 loop turns. After it the driver resets the device and gives it an empty
queue, so a late answer cannot be matched to the next request or written into a reused buffer. If the reset fails the disk is switched
off visibly. No change to the frozen transport interface. Both QEMU tests fail on the previous kernel.
**Cost:** a stuck disk blocks for 5 s per attempt, and the shell tries three names. No static memory added.
**Built, not adopted:** both are under 100 lines inside our own modules.

## 2026-12-24 — Human's ruling: one file approval covers the whole folder

**Asked:** does approving a program for `/docs/notes.txt` cover A that file, B the whole `/docs` folder, or C whichever the user picks.
**Human (verbatim):** "B is reasonable".
**A consequence to handle when building it:** today every file, the system's included, sits in the root folder, so "the folder" of a root
file would be the whole disk. The user's files need folders of their own first, and the root folder must not be offered.
**Still OPEN:** whether reading and writing are one approval or two; whether a "no" is remembered; whether approvals extend to the screen,
keyboard and network.

## 2026-12-24 — Human's ruling: reading and changing are approved separately; apps can list what they need

**Asked:** is approving a folder A one yes for reading and changing, or B asked separately.
**Human (verbatim):** "B. Probably apps will have a file that details the permissions each needs , so asking is not the only way."
**Taken as:** B is decided. The permission file is a direction ("probably"), and it fits what exists: `NAME.mf` already lists grants, and can
gain lines naming a folder and read or change.
**Still OPEN:** whether the user approves that list (once, at first start) or the list is enough by itself. Not assumed either way: the
app's author writes the file, so the second reading would let an app decide its own access, short of what `system.pol` forbids.

## 2026-12-24 — Correcting the record: killed programs were never cleaned up

**What we believed:** S6 said buffers, display and input were released on death, and only handle tables were left to do.
**What was true:** that held for exit and crash. `abiProcKillPid` marked the task dead first; the cleanup of handles and buffers looks for a
live table entry, so it found none and did nothing. One kill left 6 channels (of 64), 4 buffers and 8 handles in the slot, and
since the slot is reused, the next program would have started with a dead program's handles. Found by the new `leaktest`, on its first
kill.
**Fix:** release first, then kill, with interrupts off. A program can no longer kill itself through this call (it uses exit).
**Second leak, same test:** `hsClose` reports a freed object and expects the caller to act on it; four kernel places discarded that, so the
channel stayed. They use `chClose` now.
**What would have caught it earlier:** a count of every shared table, checked around every way to end. `kernel/process/usage.nim` is that
count; a new table is an enum value, and the `case` will not compile until it is counted.
**Not tested:** the two paths where a start fails half way (same `chClose` change, by reading). **Static memory:** none added.

## 2026-12-24 — Correcting the record: three old faults behind "flaky" device tests

The gate failed once on `pointer` (microkernel). It was not a flaky test. The build from before that day's work failed too (4 of 60
boots; the newer build 11 of 60).
**1. A ghost interrupt killed every device interrupt until reboot.** When an interrupt line drops before the CPU has asked which one it
was, the PIC reports line 15 with nothing behind it. We had no handler there, so the first chip was never acknowledged and lines 8..15
stayed blocked: mouse, keyboard (virtio), network. Seen in QEMU's `info pic` (first chip `isr=04`, second `isr=00`).
Fix: `picCheckGhost` in `drivers/pic.nim`; lines 7 and 15 have a handler from the start. A short stress run lost the mouse release in 17 of 50
boots before, 0 of 52 after, with 15 ghosts arriving and handled. `devtest input` prints the count.
**2. virtio-gpu had the bug fixed in virtio-blk the same week:** it gave up after a number of loop turns, and read every later answer one
behind; a late answer was also written to a stack address no longer in use. Both drivers now wait through `drivers/virtio/virtio_wait.nim` (5 s
of real time). After a timeout the GPU is reset and the display is off until reboot. That path is NOT tested: QEMU offers no way to stall
the GPU.
**3. The screen could differ from serial.** `putChar` did the screen copy and the serial byte in two steps; a task switch between them changed
the order, or made the other program's characters skip the screen. Now one step with interrupts off. Evidence is the code plus 0 of 88
mismatches (2 of 86 before), which alone would be too few to prove it.
**Lesson:** when a fault is fixed in one driver, look for the same loop in the others. virtio-snd has it too (open, in BACKLOG); virtio-net does not.
**Static memory:** 8 bytes.

## 2026-12-24 — C header for the dispatcher (ROADMAP 4)

**Built:** `libnimix/nimix_dispatch.h`, about 170 lines, for clients and servers. The numbers are generated from the Nim enums; the reading and
writing is written by hand. Generating that part would need a description language, which the human ruled out for K1 ("keep simple
machinery"). A MsgPack library for C was not taken: we accept five forms of it, strictly, and everything else must be refused.
**How the two sides are kept equal:** `tests/test_dispatch_c.nim` links the C header into a Nim program and compares them directly: the same
arguments give the same bytes, and about 40,000 damaged messages are judged alike. No vector file is needed. A fault put in on purpose
showed that a too long body was not covered (in C that is a write past the array); that case is in the test now.
**Changed on the way:** both sides now keep a handle only from a session message and close any other. Before, the Nim side kept the first handle of
any message, so one attached to a bad message leaked.
**Proven in QEMU:** `cdispclient` (C) runs in `dispatchtest` before the Nim client. **Static memory:** none in the kernel.
**Found while checking the test:** Nim's compile cache does not see a changed C header, so the test first passed on a header with a fault put in.
The headers' hash is now part of the compile flags. Any later test that compiles C from Nim needs the same.

## 2026-12-24 — Correct the record: ROADMAP 4 was pushed broken for Nim programs

**What happened:** `e7f3574` was reported as passing 47/47 device tests. GitHub got 45/47 (`leaks`, `dispatcher`). The local run had used a
`dispclient.elf` built three hours before the change.
**The bug:** `send(h, buf, encodeCall(buf, ...))` in `apps/nim/nimixos/dispatch_api.nim`. With `--mm:arc` Nim copies `buf` before `encodeCall` fills
it, so every Nim client sent zeros. The encoder is now called in its own statement and `send` takes an `openArray`.
**Why it was not seen here:** the Makefile rules for Nim programs listed only the main file, so a change in an imported file did not rebuild them.
All Nim program rules now have `FORCE`, like the kernel (about 6 s for all of them); C programs also depend on headers in their own folder.
**What would have caught it:** the host test compared the encoders, not the functions programs call. It does now. `make test` builds with refc, which
does not copy here; `make test-asan` builds with arc, as the programs are, and fails on the bug.

## 2026-12-24 — Disk port (ROADMAP 5, M3)

**Built:** `ipc/ports/disk_port.nim` (info, read, write), `kernel/disk/disk.nim`, `libnimix/nimix_disk.h`, grant `disk`. Same pattern as the display:
one holder, sectors travel in a buffer the caller owns. No outside code was looked for: it is a small layer over our own driver.
**One user at a time:** the kernel's FAT code and a program both keep parts of the file system in memory, so using the disk together would
destroy it. While a program holds the port, the kernel's file code is refused, one warning is logged, and no program can be started from
disk. Accepted for now; it ends when the kernel loads programs through the file server (ROADMAP 6 must solve this: the file server will
hold the disk all the time).
**Limits:** at most 16 sectors per request, because the driver polls with interrupts off. No flush: the driver does not negotiate a write cache.
**How strong the grant is:** the holder can change every file, `system.pol` included. `system.pol` allows it for the whole machine, so any
program whose manifest asks for it gets it. Programs cannot write manifests, so today only the disk image's maker decides. This must
be narrowed before apps can be installed.
**Checked by breaking it:** four protections were removed one at a time (forgetting the cache, standing aside, bounds, sealed buffers) and
`test_disk_port` failed each time. Without the sealed-buffer check the kernel itself crashes. The cache case first went unnoticed,
because a refused file call also empties the cache; `disktest wipe` was added for it.
**Cost:** 4.5 KB static memory (the port's event queue, unused for a disk, as for the display), 4 KB code.
**Correct the record:** the C tests of the libnimix headers (`tests/libnimix/test_*.c`) were not run by any make target or by CI, though the headers
said "host-tested". They all passed when run, and `make test` now runs them with ASan and UBSan.

## 2026-12-24 — File server behind the dispatcher (ROADMAP 6a, V2)

**Built:** `servers/files/`: paths and folder rules (`file_path.nim`), messages (`file_wire.nim`), FatFs over the disk port (`fat.nim`,
`diskio_port.c`), the ring-3 program. FatFs is the copy we already have; nothing new was taken in.
**Paths are refused, never repaired.** `..`, `\`, `:`, control characters, trailing dots and spaces, and names outside ASCII are refused, because
FatFs reads several of them as something else than we checked. Consequence: files with accented or non-Latin names cannot be opened
through this server until FatFs is set to UTF-8.
**Who may use what is NOT decided here.** The server takes folder rules as its start argument ("read:/docs change:/docs/out") and applies them to every
session. Without an argument nobody may touch anything. The approval store (ROADMAP 14) will supply them per program. Programs,
manifests and `system.pol` can never be changed through it, whatever the rules say.
**New syscall `nimixBufSize(handle, write)`:** a server that is lent a buffer had no way to learn its size or whether it may write to it. Believing
the sender lets any client crash the server.
**Found by the test:** the dispatcher read its clients before its servers, so it opened a session with a server that had just died. Servers now go
first. A server can still die right after a session is opened, so the promise to a client is: refused at once, or `unavailable` at the first request.
**Checked by breaking it:** without the rule check, with the client's word for the buffer size, and without returning buffers, `test_files` fails
each time. The path rules are compared with a model of how FatFs reads a path, over 300,000 random paths.
**Limits:** one request at a time per server, 30 sessions, whole requests block the others; no open files, so nothing is left half done between
requests; new files get a fixed date (no clock wired in). While it runs, no program can be started from disk (solved in the next entry).
**Cost:** no new static memory in the kernel beyond the shell test's few handles.

## 2026-12-24 — Starting programs while the file server holds the disk (ROADMAP 6b)

**Changes the plan.** The plan was that the kernel loads programs through the file server. Instead the kernel reads them itself, read-only.
**Why not through the server:** the kernel would have to wait for a program in the middle of a system call, and needs its own reader anyway to start
the server and to go on when the server dies. It would not be safer: whoever holds the disk can already change every program on it.
**The danger in reading beside another user:** FatFs adds a cluster to a folder on the disk before it clears it. For a moment the folder contains
old file contents, which a program could have written to look like a manifest. So the holder says when the file system is whole (`koSettled`, sent
by the file server after each change), and the kernel starts nothing between a write and that message. It waits up to 2 s, then refuses.
**Also needed:** the cache is dropped before each file, and a file is read with interrupts off, so the holder changes nothing meanwhile.
**Costs:** interrupts stay off while a program is read (they already did for programs started by programs). A holder that never says "settled"
stops programs from starting; it could wipe the disk anyway. After a disk error during a change nothing starts until a later change succeeds.
**What it does not give:** the goal "no file system code in the kernel" (R7) moves further away; the kernel keeps FAT for reading.
**Checked by breaking it:** ignoring the unsettled state fails `test_disk_port`; a server that never says it fails `test_files` (the first version of
that test missed it, because it started its program before the first change). Not tested: dropping the cache before each read.
**Cost:** 32 bytes static memory, 240 bytes of code.

## 2026-12-24 — Taking a service away from a running program (ROADMAP 13)

**How:** the launcher gives each program a number that is never used twice and tells the dispatcher. `khRevoke(pid, service)` sends that number on
the registration channel, which only the kernel holds. The dispatcher refuses the program's waiting and new requests and tells the server to end
its sessions. No new system call: only the kernel can revoke today.
**The server ends the session, not the kernel.** The other way was a kernel object that cuts a channel from outside. It would protect nothing more: a
server that wants to go on serving a program can always do so. So a server must be trusted with what it serves, as it already is.
**It takes away a whole service.** Taking away one folder is a change of the program's folder rules and belongs to task 14.
**Not at the same instant.** The program may get a few more answers until the server has read the message. Nobody is told when it has taken effect;
a "revoked" shown to a user would need that.
**Holes closed on the way:** a program could close its dispatcher channel and keep its file session out of reach; a session number was used
again at once, so a late message could end or hide the wrong session; the message to the server could be lost when its queue was full.
**Checked by breaking it:** five faults in the library and one in the file server, all caught. The random test also plays servers that do not read.

## 2026-12-24 — Correct the record: the dispatcher never noticed that anybody was gone

**The bug (since K2):** channel status bit 0 is documented as "a message is waiting", but was also set when the peer had closed. The
dispatcher took a peer for gone only when bit 0 was clear, so never. Dead programs stayed in its table (16 places, then every new program is
refused), a dead server could not be replaced, and the dispatcher never slept again, because a closed channel ends every wait.
**Why no test saw it:** the library test called `removeClient` directly, and the QEMU test never
checked whether the dispatcher had noticed that its clients and servers had left.
**Fix:** the bit means what it says (`chReadable`). `dispserver` had the same wrong check, so the meaning was the problem, not one caller.
**Corrects the file server entry:** "the dispatcher read its clients before its servers" was a small part of that failure; this was the cause.
**Also:** the file server's test had a step that was skipped in silence when it could not open a session. It fails loudly now, and it was that step
that would have shown that closed sessions were never reported.

## 2026-12-24 — The approval store, as a library (ROADMAP 14, first part)

**What:** `servers/files/approvals.nim`. One approval is a program file, a folder, and read or change. It gives the folder rules the file server
already understands. Nothing uses it yet. Built: under 250 lines behind our own boundary, nothing to adopt. A store is about 25 KB, not allocated anywhere yet.
**Mine, all easy to change:**
- A program is its file on the disk (`/paint.elf`), not a name it tells us. No ring-3 program can write such files.
- The root folder is refused. So a program can never be approved for a file that sits directly in the root folder: the user's files need folders.
- Revoking `/docs/out` while `/docs` is approved answers "still allowed", so that nobody is told a program is out when it is not.
- One mistake in the saved text and the whole text counts as empty: the user is asked again. A text cut off inside a line is refused, because
  half of `/docs/out` is `/docs`, which is more.
- 64 folders over all programs, 8 for one program.
**Left open on purpose:** it records only a yes, because whether a "no" is remembered is not decided. It names no file on the disk, because where a
user's approvals are kept belongs to the open question about users. It does not care who says yes, the prompt or a permission list.
**Checked:** a random test against a model, and eight faults put in by hand, all caught.
**A test of task 13 was wrong:** it read the log the moment the kernel said "revoked" and missed the dispatcher's line, which comes when the
dispatcher runs next. Seen once in six runs of the device suite. It now waits for each line.

## 2026-12-24 — Each program has its own folders at the file server (ROADMAP 14, second part)

**Before:** the file server got one set of rules as its start argument, the same for every program.
**Now:** the launcher holds the approvals and sends the file server rules, "program 7 may read /docs", on a channel of its own. The file
server knows nothing of users or approvals. The dispatcher names the same number when it opens a session.
**Why a second channel and not through the dispatcher:** the dispatcher would have to carry folder names it has no use for, and every
other server would see them.
**Order:** a program's rules are sent before it runs, and the server reads them before it serves a session. A server that starts late, or again, is
sent the rules of all running programs first and serves nobody until it has them.
**When the server cannot be told** (it takes no message for two seconds) the launcher closes the channel and the server stops. Then no
program has files until it is started again. That is the price of never having a revoke that did not arrive.
**A program is the file it was started from.** A spelling the path rules refuse (a trailing dot, a short name) gets no folders.
**Scaffolding:** the store sits in the kernel because the launcher and shell do; it moves with them. Only the test command `filetest` approves
anything: nobody asks the user, and a restart forgets everything. Both wait for the human.
**Memory:** 31 KB of static kernel memory (25 approvals, 6 running programs).
**Checked by breaking it,** in QEMU: a server that ignores which program asks, a launcher that does not pass on a revoke, a server that
ignores the closed channel: each fails `test_files`. By hand once: a server that stops reading its rules is stopped.

## 2026-12-25 — No sending by name, no killing by number (ROADMAP 8)

**Before:** any program could send a message to any server whose name it knew, take a free name itself, and end any other program by its
number. **Now:** those nine calls refuse, for good. A program reaches the servers whose channel it was given, and the dispatcher.
**Kill** is built into the shell. No program needs it, and a permission for it would be a new kind of grant that nobody has asked for.
**What went with it,** because it could be reached no other way:
- The old file server (`servers/fs`) and the ping demo. `servers/files` replaces the first.
- The audio server's outer shell. It was in no Makefile and had never been compiled (it uses the Nim word `out` as a name). Its logic
  and tests stay for V10.
- `kernel/ipc/msgpack_chan.nim`, `ipc/sip_chan.nim`, `nimixos/memregion.nim` and the test of a copied synchronous call: no users left.
**`cat`** was a WASM program that asked the old file server. It is an ELF program like `ls` now, and both use the old file calls until task 7.
**The price:** a WASM program can print, read its arguments and use events, and nothing else. It gets channels with the WASM host (V8).
The list of rights the WASM runner took is gone, because nothing depended on it any more.
**Not touched:** event topics are still open to everybody (E1). The 64 global tokens (`kernel/cap/capability.nim`) are only used by the SASOS
model's own channels and by `nimixGrantRegion`, whose tokens nothing accepts: next candidate for removal.
**Memory:** 41 KB of static memory and 10 KB of code less.
**Checked:** `abifuzz` tries every retired call and to kill every program by number while another program runs, which must survive. With the
kill put back by hand, abifuzz ends itself and the test fails. `test_syscall_table` fails if a retired number reaches anything else.
**Found:** `tests/test_shell.nim` is in no Makefile target and does not link on the host, so the shell's command parsing is only tested in QEMU.

## 2026-12-25 — A woken program runs at once (ROADMAP 9)

**Before:** the kernel switched programs only at the 10 ms tick. A program that waited kept the CPU, asleep, until the tick, and the one it
had sent a message to waited its turn after that. **Now** the switch happens at the end of the syscall or interrupt that woke the program, and
a program that waits gives the CPU away immediately.
**Measured** (`hoptest`, QEMU): 1000 requests with their answers, beside two programs that compute without a pause: 17 ticks in all. With the
new switches turned off: 8000. Real key presses: 0 ticks between the wake and the program running.
**The rules** (`kernel/process_table.nim`, "Who runs next"; built, nothing fit: the scheduler is ours and this is about 80 lines):
1. A woken program runs at once. What it interrupts goes on when it waits again.
2. A tick always goes to the ring, in order, whoever was woken. Otherwise two programs waking each other would keep a third from running.
3. A program whose turn came between two ticks keeps the CPU through the next one. Otherwise programs that go to sleep just before each tick
   would leave the others only the crumbs.
**Rejected:** putting the woken program at the front of the ring. Simple, but it breaks rule 2.
**What it costs:** a program that sends many messages is interrupted at the first one if the receiver was waiting. A batch call
(`nimixChanWriteBatch`) is one syscall and so one switch.
**A program that sleeps** still wakes at a tick and waits for its turn (ROADMAP 10). The shell is part of the kernel: when it wakes a program
it goes on until it waits itself.
**Found, a wrong belief:** the timer's switch routine (`preemptiveSwitch`) did not save the registers that a C function must preserve. It worked
only because of the code the compiler happened to make for its one caller, and crashed as soon as there was a second. `contextSwitch`, which
saves them, was there all along and unused; it is now the only one.
**Checked:** `tests/test_sched_order.nim` plays 300 random mixes of programs that try to keep the CPU, and breaking each rule makes it fail;
`hoptest` fails with the new switches off; `fault int`: a program that raises the kernel's switch interrupt itself is ended.
**Memory:** under 1 KB.

## 2026-12-25 — Sleeping until a moment (ROADMAP 10)

**What:** `nimixWaitUntil(items, n, moment)`: wait for messages until a moment on the clock programs already read (the time page). With n = 0
it only sleeps. One new syscall; `nanosleep` uses it. A moment, not a length: a program that draws every 16.7 ms says when the next frame is
due, and small delays do not add up.
**How:** the CPU's own one-shot timer (`drivers/lapic.nim`) rings at the next moment anybody sleeps until. The 10 ms tick stays what it was.
**Rejected:** a faster tick (1 ms: ten times the interrupts for everybody, and still not on time), and using the old timer chip for both (its
tick would then drift). Built, nothing fit: the driver is 100 lines of our own registers.
**The danger:** a program that naps for a microsecond again and again would wake "on time" in the middle of every other program's turn and
take it. **The limit (mine, two constants in `kernel/process_table.nim`):** a program woken by the clock may use 2 ms per tick of others'
turns, all such programs together 5 ms. What it wakes meanwhile runs on its account. It is the same for every program. A program that needs more, on
time, is the open question "who may ask for urgent service"; nothing here decides it.
**Measured** (`hoptest`, QEMU, beside two busy programs): 100 sleeps of 2 ms in about 220 ms, none early; with ticks 1000 ms. Against two such
nappers the honest program keeps its turns and they are stopped at the limit.
**Changed with it:** the rule that a turn begun just before a tick survives that tick now also holds when somebody cuts in.
**Checked:** `tests/test_sched_order.nim` now plays with real time and nappers; eight ways of breaking the rules make it fail. A ninth (choosing
a program that has no time left) does not, and does not matter: it is stopped at once. With the timer switched off by hand, sleeps end at a tick and
everything else works.
**Not tried:** real hardware, and QEMU with KVM (not available here). A CPU whose APIC is in the newer x2APIC mode gets no fine timer.
**Memory:** 4 KB static, 8 KB code.

## 2026-12-25 — Nim, picolibc and raylib in one program (ROADMAP 11, V6-0, decision D6)

**Question:** can the render server be written in Nim, reusing the executor tested on the host (`bridge/rl_server.nim`), or does it have to be
rewritten in C? **Answer: Nim.** `apps/nim/nimrl` plays the `rldemo` scene, recorded as draw commands, and the screen equals the host
render in all 256,000 pixels. Cut-off or invalid commands are refused; strings and sequences live on picolibc's malloc and do not leak; a failed
bounds check ends the program with a message and exit code 1.
**How:** `--os:any -d:useMalloc --panics:on`, linked like the C programs (Makefile, `nimrl.elf`). It is 85 KB larger than `rldemo`.
**Not shown by it:** a server with clients, or speed. The commands are made and played in one process.
**Not run:** `make test-v7` (RUI through the bridge): its submodule `vendor/naylib` is not checked out here, and CI does not run it. `bridge/rl_c.nim`
changed only by a `when`; `make test-p0`, which compiles the same file, passes.

**Correct the record: failed checks in the kernel did not say which check.** Nim prints nothing for a failed check with `--os:any`; a program must
install a hook. The kernel had none, so its panic said "fatal runtime error, see above" with nothing above, only addresses.
`kernel/init/panicoverride.nim`, written for this, was never used (Nim reads it for `--os:standalone` only) and is removed. `core/failed_check.nim`
prints the message now. The `crash-panic` test had looked only for the heading; it asks for the message now, and fails on the old kernel.

## 2026-12-25 — The window compositor (ROADMAP 12, decision D9)

**What:** `gfx/compositor.nim`, a pure library: windows open, move, change order, are drawn into; once per frame it says which rectangles to
paint and from which window. Every pixel at most once; a change nobody can see costs nothing.
**Built, not adopted:** pixman's regions (what X and Wayland use) are C, allocate, and would still need the window order on top. This is 250
lines without allocation.
**Fixed sizes:** 32 windows, 32 dirty rectangles (more are joined: some pixels too many, never too few). About 1 KB per compositor, in the
server, nothing in the kernel.
**Left out:** see-through windows, shadows, copying pixels when a window moves.
**Checked:** `tests/test_compositor.nim` compares random layouts with a full repaint, pixel for pixel (it paints about an eighth of the pixels);
15 planted bugs are all caught. Found by reading it again: a window at the far end of the number range made it stop with a range error; fixed, tested.
**Not connected:** no program uses it until the render server exists.

## 2026-12-25 — An app's permission list: still open

**Asked (2026-12-24):** when an app's permission file lists the folders it needs, does the user approve the list once (A), or is the list
enough (B)? **Human, 2026-12-25:** "I don't know yet, continue on other fronts". So neither is built; the prompt and saving approvals wait.

## 2026-12-25 — Channels have an owner, and a limit

**Problem:** one program could take all 64 message channels, and then no other program could start (the launcher needs one).
**Rule (mine, `chMayCreate` in `ipc/handles/channel.nim`):** a channel counts for the program that created it. When that one ends, it counts for
whoever keeps it alive, so letting helper programs create them does not get around the limit. A program may create one more only while it would
own no more than stay free: alone it gets 32, a second one 16, and nobody gets the last. No number to tune per program.
The kernel's own calls do not ask, because it must be able to start programs.
**Limits:** many programs together can still leave very few free. Handles (256 per program) and kernel objects (1024 in all) are not divided this way.
**Checked:** host tests, also random ones (every live channel counts for a live program). In QEMU two programs took 32 and 16 and the next one still got
its six; without the check they take 64 and it gets none. **Memory:** 2 bytes per channel end.

## 2026-12-25 — The speaker needs permission

**Problem:** two system calls let every program play sound, and the device read the samples straight from the program's memory, even after
the program had ended and the memory belonged to somebody else.
**Now:** a sound port, built like the disk port: `grant sound` in the manifest, `allow sound` in `system.pol`, one holder at a time. The samples are
copied into the driver's memory (84 KB of DMA pages, taken at boot from memory above 16 MB, nothing in the kernel image).
System calls 26 and 27 are retired; nothing but the fuzz test used them.
**Built, no survey:** a small piece in the shape the other ports have.
**What a program must know:** the device can drop the very last block, so a sound ends with one block of silence.
**The driver** gave up after 10 million loop turns and went on using the queue. It now waits 5 s, resets the device, and refuses sound until reboot.
**Checked:** `sound-port` test: the thief gets nothing, also through the old calls; a holder that ends with a full queue leaves an empty one;
the recording is the whole tone although the program scribbles over its buffer after each play. Without the copy, and without
the clean-up, the test fails. Two kernels with a device made deaf on purpose, at boot and later: sound goes off, the rest runs on.
**Also retired:** system call 21 (`grantRegion`), whose tokens nothing accepted. `capGrantRegion` in `kernel/cap/capability.nim` now has only tests as callers.
**Removed:** `tests/test_shell.nim`, which no target built and which did not link. The shell's command parsing is tested in QEMU only.

## 2026-12-25 — The audio server (V10, first part)

**What:** `servers/audio`, a ring-3 program that holds the sound port and plays for all others at once. A program needs `grant audio`, opens a session
through the dispatcher, and sends buffers of samples (44100 Hz, two channels, 16 bit; nothing else). It can set its volume, drop what is waiting, and ask how much is.
**Samples are copied into the server, not kept in the program's buffer.** The plan said "session ring" (shared memory), and holding lent buffers would
save a copy. But a program can have only 32 buffers, so one greedy client could use up the server's. The copy is 176 KB per second and program.
**The server never waits for a program.** `play` takes what fits and says how much that was; the program sends the rest later.
**Delay:** four blocks (93 ms) wait at the speaker, against gaps when the server is late. A game will want less; that needs the open question "who may
ask for urgent service". Everybody plays at normal urgency now.
**Built, not adopted:** miniaudio can mix too, but it brings its own threads and device layer; adding samples is 20 lines. It is still the plan for raylib, as a client.
**Limits:** 16 sessions for all, 4 per program, so four programs can take them all. A program that ends takes its waiting sound with it.
**Checked:** in the recording of two programs playing together, beside an attacker, every sample is right and none is missing. Taking the right away ends the
session; without the grant there is none. Ten of eleven planted bugs are caught. Not caught: leaving out the closing block of silence.
**Removed:** `servers/media/audio_logic.nim` and its test: written in June for a design with regions and pids, used by nothing.
**Memory:** 512 KB in the server's own region, nothing in the kernel.
