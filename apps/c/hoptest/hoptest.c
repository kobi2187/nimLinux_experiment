/* SPDX-License-Identifier: GPL-2.0
 * hoptest — how long does a woken program wait for the CPU?
 *   hoptest          starts `hoptest echo` and two copies of `hoptest spin`, then sends 1000 requests to echo and waits
 *                    for each answer while the other two compute without a pause. The kernel counts the ticks between
 *                    a wake and the woken program running: it must be 0 in every wake.
 *   hoptest keys     the same for a wake that comes from a device: waits for KEYS key presses beside one busy program
 *   hoptest echo     answers each message, until its peer closes
 *   hoptest spin     computes until its peer closes, and says how many rounds it got: they must not starve */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include "nimix_abi.h"
#include "nimix_input.h"

int nimixSysInfo(void *buf, int len);

#define ROUNDS 1000
#define KEYS 10
#define FOREVER 0xFFFFFFFFu

static unsigned long long stat_of(const char *name) {
    static char y[8192];
    int n = nimixSysInfo(y, sizeof y - 1);
    if (n <= 0) return ~0ull;
    y[n] = 0;
    const char *p = strstr(y, name);
    return p ? strtoull(p + strlen(name), NULL, 10) : ~0ull;
}

static int echo(void) {
    const NimixHandle mine = NIMIX_BOOTSTRAP_HANDLE;
    for (;;) {
        NimixWaitItem w = { mine, 0 };
        char b[8];
        NimixChanInfo info;
        if (nimixWait(&w, 1, FOREVER) < 0) return 1;
        if (w.ready & 1) {
            if (nimixChanRead(mine, b, sizeof b, &info) != 0 || nimixChanWrite(mine, b, info.n, NULL) != 0) return 1;
        } else if (w.ready & 2) return 0;
    }
}

static int spin(void) {
    unsigned long long rounds = 0;
    volatile unsigned x = 1;
    while (!(nimixChanStatus(NIMIX_BOOTSTRAP_HANDLE) & 2)) {
        for (int i = 0; i < 200000; i++) x = x * 31 + 7;
        rounds++;
    }
    printf("hoptest: spinner got %llu rounds\n", rounds);
    return 0;
}

static NimixHandle start(const char *what) {
    NimixChanPair p = { sizeof p, 0, 0, 0, 0, 0, 0, 0 };
    NimixSpawnReq r;
    memset(&r, 0, sizeof r);
    if (nimixChanPair(&p) != 0) return 0;
    r.n = 1; r.handle[0] = p.h1; r.rights[0] = NIMIX_RIGHT_READ | NIMIX_RIGHT_WRITE | NIMIX_RIGHT_WAIT;
    return nimixSpawn(NIMIX_BOOTSTRAP_HANDLE, "hoptest.elf", what, &r) > 0 ? p.h0 : 0;
}

static int keys(void) {
    NimixHandle port = nimix_find_port(NIMIX_PORT_INPUT), s = start("spin");
    if (!port || !s) { printf("hoptest: FAIL no keyboard, or could not start the busy program\n"); return 1; }
    nimixSleep(20);
    unsigned long long runs = stat_of("woken_runs: "), late = stat_of("woken_late_ticks: ");
    printf("hoptest: press %d keys\n", KEYS);
    for (int got = 0; got < KEYS;) {
        NimixInputEvent ev;
        int r = nimix_input_next(port, &ev);
        NimixWaitItem w = { port, 0 };
        if (r < 0 || (r == 0 && nimixWait(&w, 1, 3000) != 1)) { printf("hoptest: FAIL waiting for a key\n"); return 1; }
        if (r > 0 && ev.kind == NIMIX_IN_KEY && ev.value == 1) printf("hoptest: key %d\n", ++got);
    }
    runs = stat_of("woken_runs: ") - runs; late = stat_of("woken_late_ticks: ") - late;
    printf("hoptest: %d keys, %llu wakes, %llu ticks between wake and run\n", KEYS, runs, late);
    printf(late == 0 && runs >= KEYS ? "hoptest: keys ok\n" : "hoptest: FAIL a woken program waited\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "echo")) return echo();
    if (argc > 1 && !strcmp(argv[1], "spin")) return spin();
    if (argc > 1 && !strcmp(argv[1], "keys")) return keys();
    NimixHandle e = start("echo"), s1 = start("spin"), s2 = start("spin");
    if (!e || !s1 || !s2) { printf("hoptest: FAIL could not start the others\n"); return 1; }
    nimixSleep(20);                                                    /* everybody is running */
    unsigned long long runs = stat_of("woken_runs: "), late = stat_of("woken_late_ticks: "), t0 = stat_of("uptime_ticks: ");
    for (int i = 0; i < ROUNDS; i++) {
        int back = -1;
        NimixWaitItem w = { e, 0 };
        NimixChanInfo info;
        if (nimixChanWrite(e, &i, sizeof i, NULL) != 0 || nimixWait(&w, 1, FOREVER) != 1 ||
            nimixChanRead(e, &back, sizeof back, &info) != 0 || back != i) {
            printf("hoptest: FAIL round %d\n", i);
            return 1;
        }
    }
    runs = stat_of("woken_runs: ") - runs; late = stat_of("woken_late_ticks: ") - late; t0 = stat_of("uptime_ticks: ") - t0;
    printf("hoptest: %d round trips, %llu wakes, %llu ticks between wake and run (%llu ticks in all)\n", ROUNDS, runs, late, t0);
    printf(late == 0 && runs >= ROUNDS ? "hoptest: ok\n" : "hoptest: FAIL a woken program waited\n");
    return 0;                                                          /* our ends close: the others stop */
}
