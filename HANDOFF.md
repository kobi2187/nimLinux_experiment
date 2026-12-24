# HANDOFF.md — Session Exit Note

Last updated: 2026-12-24. (Rewritten each session; older notes are in git history.)

K2 is done: the dispatcher (Stage 2) runs in ring 3 over handles, knows a peer by the handle its messages arrive on, and is
attacked in QEMU by a hostile server and a cheating client (`dispatchtest`); Stage 1 is retired. The keyboard demo runs
(`tools/demo_keys.py`, output in `docs/demo/`): typed text reaches the granted window, a keylogger with no grant sees nothing.
K2 merged to `master` in PR #14; the demo output follows in its own PR. `ROADMAP.md` is new
(milestones, graph, next tasks). Two defects found on the way are fixed and tested: a program could write itself grants, and one disk
timeout broke the disk until reboot. The human ruled that file access is by user approval, remembered until revoked. Task 3 is done:
`leaktest` found that killed programs were never cleaned up, now fixed. Task 4 is done:
C programs reach the dispatcher through `libnimix/nimix_dispatch.h`. Task 5 is done:
the raw disk is a port held by one program (`grant disk`). Task 6a is done: `servers/files` is a
file server in ring 3 that holds the disk and serves files on dispatcher sessions; `filetest` attacks it. It is not started at boot, and
while it runs no program can be started from disk. Next: ROADMAP 6b (start programs through it), then 13. Waiting on the human: whether the user approves an app's permission list or the list is enough (blocks the prompt in 14), user switching and login, urgent service, `main`, S8c, V6.
