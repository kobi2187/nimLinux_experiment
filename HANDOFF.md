# HANDOFF.md — Session Exit Note

Last updated: 2026-12-24. (Rewritten each session; older notes are in git history.)

K2 is done: the dispatcher (Stage 2) runs in ring 3 over handles, knows a peer by the handle its messages arrive on, and is
attacked in QEMU by a hostile server and a cheating client (`dispatchtest`); Stage 1 is retired. The keyboard demo runs
(`tools/demo_keys.py`, output in `docs/demo/`): typed text reaches the granted window, a keylogger with no grant sees nothing.
K2 merged to `master` in PR #14; the demo output follows in its own PR. `ROADMAP.md` is new (milestones,
graph, next twelve tasks). Writing it exposed two defects, both reproduced: any program can rewrite `system.pol` and its manifest and
gain grants, and one disk timeout breaks the disk until reboot. Those are tasks 1 and 2. Waiting on the human: what one file
approval covers (blocks the most; access itself is by user approval, ruled 2026-12-24), user switching and login, who may ask for urgent service, `main`, S8c, the V6 decisions.
