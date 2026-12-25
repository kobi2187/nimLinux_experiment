# STATE.md — Current Status

Last updated: 2026-12-25, ROADMAP 8 to 12 done, then the channel limit, the sound port and the audio server. Earlier states of this file are in git
history; this file holds the CURRENT state only.

## Repository facts (so no session rediscovers them)
- Default branch is **`master`**; `main` is stale (14+ commits behind). Base new work on `master`.
- Work on the session branch, push only there, PRs are drafts, never merge unless the human asks.
- Toolchain: Nim 2.2.4 at `/opt/nimtc/nim-2.2.4/bin` (put it on PATH); QEMU 8.2.2 (TCG) + OVMF.
- Safe make targets: `test`, `test-devices`, `test-qemu-models`, `test-structured`, `disk-add-apps`.
  **Never bare `make`** (its default target opens an interactive QEMU).
- Gate before any push: all four test targets green, run once and alone (AGENTS.md, VERIFY). CI parity (`test-asan`, `test-valgrind`, `test-wasm`, `test-v2`) was re-run clean on 2026-12-01 in the rebuilt container (meson installed now).
- 2026-11-24: the container was recreated and the toolchain reinstalled (Nim at `/opt/nimtc`, QEMU, grub, mtools, meson, clang, wasi-libc, msgpack4nim); as of 2026-12-01 every gate target and CI-parity target passes there. A fresh container needs the same steps again (no setup script yet).
- 2026-12-24: new container again; the steps in `.github/workflows/test.yml` (apt, Nim to `/opt/nimtc`, nimble, submodules, pip) are enough to rebuild the toolchain.
- Last gate (2026-12-25, a446f2f): every target passes, including asan, valgrind, arc, wasm, v2; devices 59/59 on all three kernels.
- `make iso-all` builds ONE combined ISO; the per-kernel ones are `nimixos-<model>.iso`. Host-test targets run in parallel need separate `XDG_CACHE_HOME`s.

## Awaiting human (decisions only the human can make; **unanswered means OPEN: nothing is built on a recommendation**)
| asked | question | blocks | my recommendation (NOT a decision) |
|-------|----------|--------|--------------------------------------|
| 2026-12-24 | **When an app's permission file lists the folders it needs, who says yes?** A the user approves the list once, at first start; B the list is enough, nobody is asked. **Answer 2026-12-25: "I don't know yet, continue on other fronts"** | the prompt and store (ROADMAP 14) | A |
| 2026-12-24 | Do approvals also apply to the other grants (screen, keyboard, network), or do those stay as manifest + `system.pol`? The ruling answered a question about files | nothing yet; they stay as they are | undecided |
| 2026-11-17 | **On a user switch, what happens to the first user's running programs**: A end them, B keep running sealed, C freeze, D (yours) save their state so they close but can resume | the session/login design; per-user budgets; the launcher's per-user token list; what a program must be able to save | undecided, left for you |
| 2026-11-17 | **What proves who logs in** (nothing, a password, a device) and where a user's token set is stored | login; the user-token file format; where file approvals are saved (ROADMAP 14) | undecided; the foolish-user rule (a user's tokens never include the system's authority) holds either way |
| 2026-11-15 | `main` is stale: fast-forward it to `master` or delete it | nothing | fast-forward, then delete later; left as is meanwhile |
| 2026-12-01 | **Who may ask for urgent service?** Today every program is capped at "normal" urgency by the dispatcher; the audio and render servers will need "realtime"/"interactive". Options: a line in the program's manifest plus an allowance in `system.pol` (like the other grants); or only servers the launcher marks (a program cannot ask); or a per-user setting | the audio and render servers only (nothing else) | manifest line + policy allowance, same shape as every other grant |
| 2026-11-14 | S8c: language domains (checked safe Nim subset) for the SASOS model | S8c only | keep PROPOSED |

**Decided 2026-12-24:** file access is by user approval, remembered until revoked; one approval covers the file's whole folder; reading and changing are asked separately. **Decided 2026-12-01:** the AGENTS.md process experiment: human verdict "verdict is good" (keep it). **Decided 2026-11-24:** wire formats: services use MsgPack; device ports keep their fixed packed records (documented exception: interrupt context, no allocation). **Decided 2026-11-17 (see DECISIONS):** screen capture = Option A (held by the compositor, triggered by the user's key chord, built with the render server V6); users are a token set, several per machine, one active at a time; display ownership = handle-only (D3 option A), BUILT.

## Built (the foundation, by layer; details in BACKLOG status table and DECISIONS)
- **Authority:** per-task handle tables with generations, rights that only narrow, badges, move/duplicate/
  close; channel endpoint pairs; `spawn` guarded by a process handle; manifests + system policy.
- **Memory isolation:** every ring-3 task on its own page tables; buffers owned per 4 KB page (move/lend/
  share, in channel messages); all RAM mapped for the kernel only.
- **Waiting and cost:** `Wait` on a set of channel ends; batch read/write; per-task syscall counts.
- **Display/graphics:** virtio-gpu console, display ABI v2 (modes), raylib on NimixOS pixel-exact, input.
- **Services still scaffolding:** event topics, the open file calls, the shell as the
  one ambient authority (ARCHITECTURE §0 lists scaffolding).

## The picture (rewritten at every STEP BACK; 2026-11-15)

**1. Where we stand**
| # | goal (VISION) | state | evidence / gap |
|---|---------------|-------|----------------|
| 1 | composable, host-testable modules | **strong** | pure libraries with host tests: handles, channels, buffers, address spaces, manifests, arena |
| 2 | three interchangeable kernel models | **strong** (2026-11-15) | the 16-test harness AND the 39-test device suite (isolation, handles, spawn, buffers, display, input) pass on monolithic, microkernel and SASOS |
| 3 | dispatcher as the QoS/concurrency hub | **partial** (2026-12-01) | Stage 2 (K2) runs in ring 3 over handles and is attacked in QEMU (hostile server, cheating client); the new file server (`servers/files`) is its first real service, used by a test program only; C client header done; a service can be taken away from a running program (13) |
| 4 | CPS coroutines for servers | **weak** | the actor primitive is tested but no server uses it since the Stage 2 dispatcher is a plain state machine; decide whether this goal still stands |
| 5 | raylib graphics + audio | strong for direct rendering | pixel-exact on NimixOS; of the render server (V6) two parts exist: its command executor runs as a program (`nimrl`), and the window compositor is a tested library; no server yet; the audio server plays several programs at once, but raylib does not use it yet |
| 6 | capabilities as the only access control | **strong for input and display, weak for files** (2026-12-24) | programs, manifests and `system.pol` can no longer be written from ring 3 (stopgap, `self-grant` test), but every other file is open to every program; handles, rights, spawn, per-task spaces tested; keyboard/mouse (keylogger test) and the screen (overlay test) and the speaker (`sound-port` test) are capability-only; no program can send to a server by name or kill another one (2026-12-25). Still ambient: the remaining event topics, the file system calls; the shell holds every right |

**2. Leaves I do on my own**: ROADMAP section 5, every row marked "yes", in the order given there.

**3. Needs direction** (each will be asked in the question template; first = blocks the most)
- **E1 event server**: how a subscription is a handle; a new subsystem boundary.
- **S2k-b2** fold the buffers table into the handle table: changes the frozen buffers API (logged in both projects).
- **R0 device capabilities** (interrupt/MMIO/DMA as handles), **V6 render server** (12 decisions open), **V8 userspace WASM host**, **S8c language domains**.
- **`main` branch**: fast-forward or delete.

**4. Results you could see next** (you choose the focus; each is a demo you can run)
| # | what you would see | what it takes | decisions needed |
|---|--------------------|---------------|------------------|
| a | ~~**Three kernels, one table**~~ **DONE 2026-11-15**: 39/39 on monolithic, microkernel and SASOS | — | — |
| b | ~~**Keys reach only the program given the port**~~ **DONE 2026-11-17**: a keylogger beside the real client gets nothing; the `input` topic is gone (`keyboard-isolation`) | — | — |
| c | **The shell as an ordinary program**: `shell.elf` started by the launcher with only the rights its manifest grants; the kernel keeps a serial console | R5/R6 console server + userspace shell (needs b's patterns) | K3, K1 |
| d | **Two windows on screen**, overlapping, each drawn by a different app, composed by a render server; a hostile client is refused | V6 slices (needs K1, K2, K3, M1, M2) | the 12 open V6 decisions, K1, K2, K3 |
| e | **A WASM app (the RUI counter) running in a userspace host** with no WASM code in the kernel | V8 (needs K2) | V8 boundary |
| f | ~~**Sound through an audio server**~~ **DONE 2026-12-25**: `audiotest` plays two programs at once | — | — |

## Next in order
ROADMAP section 5: 1 to 6 and 8 to 13 are done; 14: the store library is done and each program has its own folders at the file server; the prompt and saving to disk wait for answers; then 7. Meanwhile: known bugs in BACKLOG, and sound for raylib through the audio server (rest of V10).

## Process log (AGENTS.md experiment; see AGENTS.md, last section)
| session | rediscovered facts | pushes without gate | test-fault reds | human repeats | ORIENT lines | runtime-only bugs a static check could catch |
|---------|-------------------|---------------------|-----------------|---------------|--------------|------|
| 2026-12-25 (audio server) | 0 | 0 | 1 | 0 | not counted | 0 |
| 2026-12-25 (channel limit, sound port) | 0 | 0 | 1 | 0 | not counted | 0 |
| 2026-12-25 (ROADMAP 11, 12) | 0 | 0 | 2 | 0 | not counted | 1 (a number overflow in the new compositor, found by reading; the type check stopped it loudly) |
| 2026-12-25 (ROADMAP 10) | 0 | 0 | 1 | 0 | not counted | 0 |
| 2026-12-25 (ROADMAP 9) | 0 | 0 | 1 | 0 | not counted | 1 |
| 2026-12-25 (ROADMAP 8) | 0 | 0 | 0 | 0 | not counted | 0 |
| 2026-12-24 (ROADMAP 13) | 0 | 0 | 0 | 0 | not counted | 1 (a "message waiting" bit that was also set for "peer closed", unnoticed since K2) |
| 2026-12-24 (ROADMAP 6) | 0 | 0 | 0 | 0 | not counted | 0 |
| 2026-12-24 (ROADMAP 3 and 4) | 0 | 1 (the gate ran, but on programs built before the change; the Makefile now always rebuilds them) | 0 | 0 | not counted | 1 (an array copied before it was filled) |
| 2026-11-17 (K3, display port, guard page) | 0 | 0 | 4 (spawntest's `display`, the `read` return, the wait right, isotest's offset) | 3 (never assume a decision; questions in the template; ask in plain words) | ~600 | 2 (PS/2 topics still published; a stale offset the guard exposed) |
| 2026-11-15 (before the revision, S8b + S3a) | 3 (default branch, bare `make`, `-fPIE` link) | 0 | 4 | 2 | ~3,700 | 3 (free RAM starved by static growth; channel-read return convention; right missing on a handle) |
