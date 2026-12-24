# HANDOFF.md — Session Exit Note

Last updated: 2026-12-24. (Rewritten each session; older notes are in git history.)

K2 is done: the dispatcher (Stage 2) runs in ring 3 over handles, knows a peer by the handle its messages arrive on, and is
attacked in QEMU by a hostile server and a cheating client (`dispatchtest`); Stage 1 is retired. The keyboard demo runs
(`tools/demo_keys.py`, output in `docs/demo/`): typed text reaches the granted window, a keylogger with no grant sees nothing.
K2 merged to `master` in PR #14; the demo output follows in its own PR. Next: fix the virtio-blk timeout (BACKLOG, Known bugs), then V2, moving the file server behind
the dispatcher. Waiting on the human: user switching and login, who may ask for urgent service, `main`, S8c, the V6 decisions.
