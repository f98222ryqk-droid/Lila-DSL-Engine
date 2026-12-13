/* profile_mem_probe.c — the live big/huge memory-declaration proof.
 *
 * v31.2.1: the audit's first finding (v23.14) was big/huge shipping DEAD
 * ON ARRIVAL — both presets declared 4MB/8MB against derived maps of
 * 7MB/23MB, and core.zig's comptime guard refused to compile either.
 * The v26.3 fix raised the declarations to 8MB/24MB; v29.1 re-verified
 * them live and refreshed the rig; this probe makes that check a
 * one-command re-proof: it dlopens each SHIPPED rig .so
 * (runtime/bench_{default,big,huge}/liblila_all.so) and prints the
 * engine's OWN view of its declared memory (lila_mem_mb) + versions.
 *
 * Catches three rot classes: (a) a hand-edited engine_profiles.sh that
 * re-introduces an under-declared preset (the build would pass --map
 * on custom values while the shipped presets are dead again), (b) a rig
 * whose .so was built from a profile other than its name (the stale-rig
 * trap verify.sh gate 6's linkage check cannot see), and (c) — v50 — a
 * rig whose .so predates the CURRENT engine release (the v35-era trio
 * rode four rungs unnoticed: the linkage check passes, the mem tiers
 * pass, and nothing else looks). The abi/engine pin below is the
 * two-implementation discipline: every ENGINE_VERSION bump must touch
 * this probe too, or the battery says so, loudly.
 *
 * Build+run from the repo root:
 *   cc -O2 -o /tmp/profile_mem_probe scripts/profile_mem_probe.c -ldl \
 *     && /tmp/profile_mem_probe .
 * (or pass the repo root as argv[1]; defaults to the CWD)
 */
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

typedef int (*i32_fn)(void);

/* v50: the staleness pin — the CURRENT C ABI / engine release (lila_c.zig
 * / lila.h). Bump BOTH when the engine version moves. v63: engine 28
 * (the typed rig views; ABI additive — stays 7). v74: ABI 8 (the mosaic
 * analytic feed) — engine stays 28 (host surface only). */
#define WANT_ABI 8
#define WANT_ENGINE 28

static int probe(const char *root, const char *label, const char *rel,
                 int want_mb) {
    char path[512];
    snprintf(path, sizeof path, "%s/runtime/bench_%s/liblila_all.so", root, rel);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) { printf("%-8s FAIL: dlopen %s: %s\n", label, path, dlerror()); return 1; }
    i32_fn mem = (i32_fn)dlsym(h, "lila_mem_mb");
    i32_fn abi = (i32_fn)dlsym(h, "lila_abi_version");
    i32_fn eng = (i32_fn)dlsym(h, "lila_engine_version");
    if (!mem || !abi || !eng) { printf("%-8s FAIL: missing symbols\n", label); return 1; }
    int got = mem();
    int got_abi = abi(), got_eng = eng();
    int bad = (got != want_mb);
    int stale = (got_abi != WANT_ABI || got_eng != WANT_ENGINE);
    printf("%-8s live-declared mem=%d MB (want %d)  abi %d, engine %d  %s\n",
           label, got, want_mb, got_abi, got_eng,
           bad ? "<- MISMATCH" : (stale ? "<- STALE RIG (rebuild: scripts/build_engine.sh --so ...)" : "ok"));
    dlclose(h);
    return bad | stale;
}

int main(int argc, char **argv) {
    const char *root = (argc > 1) ? argv[1] : ".";
    printf("repo root: %s\n", root);
    int bad = 0;
    bad |= probe(root, "default", "default", 2);
    bad |= probe(root, "big",     "big",     8);
    bad |= probe(root, "huge",    "huge",    24);
    if (bad) {
        printf("FAIL: a shipped rig .so declares the wrong memory tier or a stale engine (classes: dead-profile v23.14/v26.3, stale-rig v50 — rebuild with scripts/build_engine.sh --so runtime/bench_<name> <name>)\n");
        return 1;
    }
    printf("PASS: live rig declares default=2 big=8 huge=24 MB, abi %d/engine %d (the v23.14 dead declarations 4/8 are gone; the v35-era stale rig is too)\n",
           WANT_ABI, WANT_ENGINE);
    return 0;
}
