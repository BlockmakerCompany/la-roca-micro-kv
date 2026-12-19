/* -----------------------------------------------------------------------------
 * Suite: tests/unit/concrete_geom_test.c  (T1.1.1)
 * Project: La Roca Micro-KV
 * Responsibility: Pure geometry/HOSTNAME ordinal unit tests for Story 1.1.
 * Build: gcc -no-pie concrete_geom_test.c build/concrete_geom.o build/shard_mask.o
 * -------------------------------------------------------------------------- */
#include <stdio.h>
#include <string.h>

extern long concrete_hostname_node(const char *hostname);
extern unsigned long concrete_parse_u64(const char *s, unsigned long max);

static int failures;

static void expect_node(const char *h, long want) {
    long got = concrete_hostname_node(h);
    if (got != want) {
        printf("FAIL hostname %-16s expected %ld got %ld\n", h, want, got);
        failures++;
    }
}

static void expect_u64(const char *s, unsigned long max, unsigned long want) {
    unsigned long got = concrete_parse_u64(s, max);
    if (got != want) {
        printf("FAIL u64 %-12s max=%lu expected %lu got %lu\n", s, max, want, got);
        failures++;
    }
}

int main(void) {
    /* HOSTNAME ordinal extraction (12 roadmap vectors) */
    expect_node("la-roca-kv-0", 0);
    expect_node("la-roca-kv-14", 14);
    expect_node("roca-grid-12", 12);
    expect_node("my-app-15", 15);
    expect_node("my-app-16", -1);
    expect_node("nohyphen", -1);
    expect_node("trailing-", -1);
    expect_node("bad-01", -1);
    expect_node("bad-1x", -1);
    expect_node("", -1);
    expect_node("x-9z", -1);
    expect_node("x-001", -1);

    /* Strict integer parsing: empty, negative, overflow, trailing junk */
    expect_u64("9090", 65534, 9090);
    expect_u64("0", 65534, 0);
    expect_u64("65534", 65534, 65534);
    expect_u64("65535", 65534, (unsigned long)-1);
    expect_u64("", 65534, (unsigned long)-1);
    expect_u64("-5", 65534, (unsigned long)-1);
    expect_u64("12abc", 65534, (unsigned long)-1);
    expect_u64("18446744073709551616", ~0UL, (unsigned long)-1);
    expect_u64("07", 65534, 7);

    if (failures) {
        printf("T1.1.1: %d failure(s)\n", failures);
        return 1;
    }
    printf("T1.1.1: all geometry/HOSTNAME vectors PASS\n");
    return 0;
}
