# ROADMAP.md: where NimixOS is going, and in what order

Last updated: 2026-12-24. This is the overview: assessment, milestones, dependency graph, impact, next tasks.
Goals and principles live in `VISION.md`, per-item status and done-checks in `BACKLOG.md`, open questions in `STATE.md`.
The June version is `docs/archive/ROADMAP.2026-06-23.md`; its milestones no longer match the design.

## 1. Where we are

| # | goal (VISION.md) | state | why |
|---|------------------|-------|-----|
| 1 | Modules testable on the host | strong | the state-heavy parts are pure libraries with property or model tests |
| 2 | Three kernels from one codebase | strong | the 44-test device suite passes on monolithic, microkernel and SASOS (2026-12-24) |
| 3 | Dispatcher as the hub | partial | the new file server is its first real service (task 6); so far only a test program uses it |
| 4 | CPS coroutines for servers | weak | no server uses them since the Stage 2 dispatcher became a plain state machine |
| 5 | Raylib graphics and audio | half | direct drawing works; no windows; an audio server exists (2026-12-25), raylib does not use it yet |
| 6 | Capabilities as the only access control | weak for files | keyboard and screen are closed; ordinary files are open to every program |

**Two defects found while writing this, both fixed 2026-12-24 (tasks 1 and 2):** a program with no grants could rewrite its own
manifest and `system.pol` and be granted `spawn display input` on its next start; and one disk timeout broke the disk until reboot.

## 2. Milestones

Each one ends in something you can run or watch.

| | milestone | done when | needs you? |
|---|-----------|-----------|------------|
| **A** | Solid ground | a slow disk recovers by itself; no program can change policy, manifests or programs; nothing leaks when a program dies | no |
| **B** | Files by permission | a program with no approval cannot read or write a single file; one with it reaches only what the user approved | one question (section 6) |
| **C** | No open doors | named channels and global event topics are gone; every call needs a handle | E1, the event server's design |
| **D** | Responsive | a woken program runs at once, not at the next 10 ms tick | no |
| **E** | Two windows | two apps overlap on screen; keys go to the focused one; a hostile client is refused | D1, D5, D8, D10, D12 in `docs/proposals/render_server_v6.md` |
| **F** | The shell is a program | typing in a window runs shell commands; the shell holds only its grants | the console server's boundary |
| **G** | A sandboxed app | the RUI counter runs in a userspace WASM host; the frame-time comparison with direct drawing is measured | the WASM host's boundary (V8) |
| **H** | Sound and network | a tone plays and a download runs, each through its own server | who may ask for urgent service |
| **I** | People | log in, log out, switch user | user switching, what proves login |

## 3. Dependency graph

```mermaid
graph TD
  T1[1 disk timeout] --> T5[5 block port]
  T2[2 protect policy files] -.replaced by.-> T7
  T3[3 death cleanup] --> T6
  T4[4 dispatcher C header] --> T7
  T5 --> T6[6 file server behind dispatcher]
  T6 --> T7[7 apps use it; file syscalls removed]
  T6 --> T13[13 revoke a session]
  T13 --> T14[14 approval prompt and store]
  T14 --> T7
  T7 --> MB((B files by permission))
  T7 --> T8[8 remove named channels]
  T8 --> E1[E1 event server] --> MC((C no open doors))
  T9[9 run on wake] --> T10[10 fine timer] --> MD((D responsive))
  T11[11 Nim + raylib ELF spike] --> V6[V6 render server]
  T12[12 compositor library] --> V6
  MB --> V6
  MD --> V6
  V6 --> ME((E two windows)) --> MF((F shell is a program))
  ME --> MG((G sandboxed app))
  WH[V8 WASM host] --> MG
  MD --> MH((H sound and network))
  MB --> MI((I people))
  MF --> MI
```

Longest chain: 5 → 6 → 13 → 14 → 7 → V6 → E → F → I. The strict technical needs of V6 are the dispatcher and the ports, which exist;
B and D come first by choice, so that windows are not built over open file access and 10 ms delays.

## 4. Impact: what matters most

- **High, unlocks others:** the file path (5, 6, 7). It is the first real service through the dispatcher (goal 3) and closes
  the largest hole (goal 6).
- **High, protects everything:** 1, 2, 3. Later results cannot be trusted on a disk that dies or a policy anyone can edit.
- **High, visible:** the render server. It is the largest piece and also waits on the most decisions.
- **Medium:** 9, 10. Every server gains, but nothing is blocked today.
- **Low for now:** SASOS language domains (S8c), GPU acceleration, TFTP, ext2, Pango, a compiler target. No milestone needs them.

## 5. The next tasks

"Alone" means I can finish it without a decision from the human.

| # | task | alone? | done when | why it is worth doing |
|---|------|--------|-----------|-----------------------|
| 1 | **DONE.** Fix the disk timeout: wait by time; reset or drain the queue after giving up, so a late answer is never matched to a new request | yes | a QEMU test chokes the disk, frees it, and reads correctly afterwards | one slow moment killed the disk until reboot, and could fail any test at random |
| 2 | **DONE.** Refuse ring-3 writes to `system.pol`, `*.mf` and program files | yes | a QEMU attacker with no grants stays at `grants: none` on its second start | any program could give itself every grant; a small stopgap closes that while 5 to 7 are built |
| 3 | **DONE.** Death cleanup: handles, channels, sessions (S6) | yes | a leak test starts and kills programs many times; every table returns to its starting count | servers stay up while clients come and go; a small leak per client ends in a full table |
| 4 | **DONE.** Generate a C header for the dispatcher messages | yes | the C side passes the same test vectors as the Nim side | C programs cannot talk to the dispatcher yet, and `libnimix/fs.c` must (task 7) |
| 5 | **DONE.** Block device port (M3), same pattern as keyboard and display | yes | only the holder can read sectors; an attacker without it cannot | the file server needs the disk without the kernel's file code; needs 1 |
| 6 | **DONE.** File server behind the dispatcher (V2); the kernel can start programs while the server holds the disk | yes | a client reads through it; `../` escapes fail; a dead server gives "unavailable" ; programs start while the server runs, and after it died | the first real test of the dispatcher design; faults are cheapest to find with one service |
| 7 | Move `libnimix`, `ls`, `cat` to the file service, then remove the file syscalls | after 14 | a program without an approval cannot open anything | this is the actual fix; task 2 is only a stopgap, and reading is still open until this lands |
| 8 | **DONE.** Remove the named channels (`chanSend`) and the open `kill` call (any program can kill any other today), after moving or retiring their users (old file server, audio, ping) | yes | the syscalls are gone and `abifuzz` confirms it | any program can post to any named server; leftover old paths get copied |
| 9 | **DONE.** Run a woken program immediately (S4) | yes | a test counts zero timer ticks between wake and run | every request through a server waits up to 10 ms per hop; a key press makes several hops and the budget is 33 ms |
| 10 | **DONE.** Timer finer than 10 ms (S4) | yes | a 2 ms sleep does not wait for the 10 ms tick | a 60 fps frame is 16.7 ms, so a 10 ms tick cannot pace it; audio needs it too |
| 11 | **DONE: yes, it works.** Spike: Nim + picolibc + raylib in one program, drawing one frame (V6-0) | yes | it draws a frame on NimixOS, or we know why not | the biggest technical unknown of the render server; "no" changes its language, so find out early |
| 12 | **DONE.** Compositor as a pure library: window order, overlap, damage | yes | random layouts: the incremental result equals a full redraw, pixel for pixel | the hard logic of two windows, testable on the host now, and needed whichever way the V6 decisions go |
| 13 | **DONE.** Revoke a session the dispatcher has handed out | yes | after a revoke the program's next file request fails, while it is running | "until revoked" has to mean now, not after the program restarts; the mechanism exists; nothing a user can press uses it until 14 |
| 14 | Approval prompt and store. **Store and per-program folders done**; left: the prompt, and saving to disk | after section 6 | first use asks; a yes survives a reboot; a revoke stops it; a program cannot draw or answer the prompt itself | this is the human's ruling of 2026-12-24 |

**Order.** 1 to 6 and 8 to 13 are done. Left: 14 (the prompt and saving to disk), then 7. Both wait for the human.

**Left out on purpose:** the full render server, event server and WASM host (each needs decisions first); audio and network
(they need D, and nothing else waits for them); login (undecided).

## 6. File approvals: what is decided, what is open

Decided by the human, 2026-12-24: file access is by user approval, remembered until revoked; one approval covers the file's whole
folder; reading and changing are asked separately; an app will probably also have a file listing the permissions it needs, so asking
while it runs is not the only way. Open: whether the user approves that list, or the list is enough by itself. It blocks only the prompt
(task 14). See `STATE.md`, "Awaiting human".
