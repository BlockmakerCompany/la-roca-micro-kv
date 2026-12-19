/* -----------------------------------------------------------------------------
 * Suite: tests/unit/shard_mask_test.c  (T3.2.1)
 * Project: La Roca Micro-KV
 * Responsibility: ROCK_SHARD_MASK grammar (hex, letters, ranges, misc, errors).
 * Build: gcc -no-pie shard_mask_test.c build/concrete_geom.o build/shard_mask.o
 * -------------------------------------------------------------------------- */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char concrete_cfg[];
extern char *concrete_envp;
extern void shard_mask_init(void);

#define MASK_OFF 28
#define NODE_OFF 26
#define NODES_OFF 38

static uint32_t mask_of(const char *spec);

static uint32_t mask_of_node(const char *spec, int node, int nodes) {
    concrete_cfg[NODE_OFF] = (char)node;
    concrete_cfg[NODES_OFF] = (char)nodes;
    return mask_of(spec);
}

static uint32_t mask_of(const char *spec) {
    char buf[256];
    char *envp[2];
    if (spec) {
        snprintf(buf, sizeof buf, "ROCK_SHARD_MASK=%s", spec);
        envp[0] = buf;
    } else {
        envp[0] = NULL;
    }
    envp[1] = NULL;
    concrete_envp = (char *)envp;
    shard_mask_init();
    return *(uint32_t *)(concrete_cfg + MASK_OFF);
}

static int dies_with(const char *spec, int want) {
    pid_t p = fork();
    if (p == 0) {
        mask_of(spec);
        _exit(0);
    }
    int st = 0;
    waitpid(p, &st, 0);
    int code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
    if (code != want) {
        printf("FAIL %-16s expected exit %d got %d\n", spec ? spec : "(null)", want, code);
        return 0;
    }
    return 1;
}

static int failures;

static void expect_mask(const char *spec, uint32_t want) {
    uint32_t got = mask_of(spec);
    if (got != want) {
        printf("FAIL mask %-18s expected 0x%08x got 0x%08x\n", spec ? spec : "(null)", want, got);
        failures++;
    }
}

int main(void) {
    expect_mask(NULL, 0x07FFFFFF);
    expect_mask("0x000001FF", 0x000001FF);
    expect_mask("0X1F", 0x1F);
    expect_mask("a-c,z,misc", (1u << 0) | (1u << 1) | (1u << 2) | (1u << 25) | (1u << 26));
    expect_mask("z", 1u << 25);
    expect_mask("A-C", 0x7);
    expect_mask("a-i,j-r,s-z,misc", 0x07FFFFFF);
    expect_mask("misc", 1u << 26);

    /* "auto": even partition across the node count */
    expect_mask("auto", 0x07FFFFFF);                 /* node 0 of 0 -> 1 */
    uint32_t m0 = mask_of_node("auto", 0, 3);
    uint32_t m1 = mask_of_node("auto", 1, 3);
    uint32_t m2 = mask_of_node("auto", 2, 3);
    if (m0 != 0x1FF) { printf("FAIL auto n0 0x%x\n", m0); failures++; }
    if (m1 != 0x3FE00) { printf("FAIL auto n1 0x%x\n", m1); failures++; }
    if (m2 != 0x7FC0000) { printf("FAIL auto n2 0x%x\n", m2); failures++; }
    if ((m0 | m1 | m2) != 0x07FFFFFF || (m0 & m1) || (m0 & m2) || (m1 & m2)) {
        printf("FAIL auto partition not disjoint/full\n"); failures++;
    }

    /* "m0|m1|m2": per-node list */
    if (mask_of_node("a-i|j-r|s-z,misc", 1, 3) != 0x3FE00) { printf("FAIL list n1\n"); failures++; }
    if (mask_of_node("a-i|j-r|s-z,misc", 2, 3) != 0x7FC0000) { printf("FAIL list n2\n"); failures++; }
    if (mask_of_node("a-i|j-r|s-z,misc", 4, 3) != 0x1FF) { printf("FAIL list wrap\n"); failures++; }

    const char *bad[] = {"", "0x0", "0x08000000", "z-a", "a-", ",a", "a,", "a,,b",
                         "1a", "misc-x", "a-zz", NULL};
    for (int i = 0; bad[i]; i++)
        if (!dies_with(bad[i], 1))
            failures++;

    if (failures) {
        printf("T3.2.1: %d failure(s)\n", failures);
        return 1;
    }
    printf("T3.2.1: shard mask grammar PASS\n");
    return 0;
}
