# HANDOFF.md — Session Exit Note

Last updated: 2026-12-25. (Rewritten each session; older notes are in git history.)

ROADMAP 1 to 6 and 8 to 13 are done, and 14 in part, all in PR #15 (draft). A file server in ring 3 (`servers/files`) holds the disk and serves
files behind the dispatcher; each program has its own folders there, and a service or a folder can be taken away while the program runs.
Newest: an audio server (`servers/audio`, try `audiotest`) plays several programs at once; raylib does not use it yet. Before that: one program can no longer take every message channel, and only a program granted `sound` can play (`ipc/ports/sound_port.nim`). Earlier: the render server's command executor runs on NimixOS as a Nim program with raylib (`nimrl`), and the window compositor exists as a
tested library (`gfx/compositor.nim`). Before them: a program can sleep until a moment (`nimixWaitUntil`, `drivers/lapic.nim`), and a woken program runs at once instead of at the next
10 ms tick (`kernel/task_switch.nim`). Also: the named channels and the kill call are gone, so a program can no longer send to a server it was not given or end another program;
`kill <pid>` is a shell command. Still open to every program until task 7: the old file calls (`ls`, `cat` and `libnimix/fs.c` use them), and the
event topics (E1). The file server is not started at boot, and only the test command `filetest` approves anything. The numbered roadmap has nothing left that needs no answer; sound for raylib (rest of BACKLOG V10) and the known bugs do not need one. Blocked on the human: whether the user approves an app's permission list or the list is enough (answer 2026-12-25: "I don't know yet"; the prompt in 14, then 7), where approvals
are saved, user switching and login, urgent service, `main`, S8c, V6.
