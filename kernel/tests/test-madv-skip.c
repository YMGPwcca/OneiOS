/*
 * Host test of the exact 0089 production predicate (hosted_madv_skip.h,
 * extracted from the patch). This compiles the shipped inline function; it
 * does not model XNU mapping concurrency.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include "hosted_madv_skip.h"

static unsigned checks;

static void
check(const char *name, bool got, bool want)
{
	checks++;
	if (got != want) {
		fprintf(stderr, "FAIL %s: got %d want %d\n", name, got, want);
	}
}

int
main(void)
{
	const uint32_t min_pages = (uint32_t)((1024ULL << 20) >> 12); /* 4 KiB: 262144 */
	const int64_t inf = HOSTED_MADV_SKIP_LIMIT_INFINITY;

	/* enabled / map / pmap / ledger gates */
	check("basic", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), true);
	check("disabled", hosted_madv_skip_allowed(false, true, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), false);
	check("no map", hosted_madv_skip_allowed(true, false, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), false);
	check("kernel pmap", hosted_madv_skip_allowed(true, true, true, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), false);
	check("limit query failed", hosted_madv_skip_allowed(true, true, false, false, 64 << 10,
	    2 * 1024 * 1024, min_pages, inf, 0), false);
	check("query failed with zero limit", hosted_madv_skip_allowed(true, true, false, false, 64 << 10,
	    2 * 1024 * 1024, min_pages, 0, 0), false);
	check("unlimited ledger", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, inf, 0), false);

	/* byte bounds */
	check("zero bytes", hosted_madv_skip_allowed(true, true, false, true, 0,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), false);
	check("4 MiB", hosted_madv_skip_allowed(true, true, false, true, 4ULL << 20,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), true);
	check("4 MiB + 1", hosted_madv_skip_allowed(true, true, false, true, (4ULL << 20) + 1,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 256LL << 20), false);

	/* headroom */
	check("headroom -1", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    min_pages - 1, min_pages, 4LL << 30, 256LL << 20), false);
	check("headroom at minimum", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    min_pages, min_pages, 4LL << 30, 256LL << 20), true);

	/* limit / balance */
	check("zero limit", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, 0, 0), false);
	check("negative limit", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, -1, 0), false);
	check("negative balance", hosted_madv_skip_allowed(true, true, false, true, 64 << 10,
	    2 * 1024 * 1024, min_pages, 4LL << 30, -1), false);
	check("balance at half", hosted_madv_skip_allowed(true, true, false, true, 1,
	    2 * 1024 * 1024, min_pages, 4LL << 30, 2LL << 30), false);
	check("balance + bytes at half", hosted_madv_skip_allowed(true, true, false, true, 1,
	    2 * 1024 * 1024, min_pages, 4LL << 30, (2LL << 30) - 1), false);
	check("balance + bytes below half", hosted_madv_skip_allowed(true, true, false, true, 1,
	    2 * 1024 * 1024, min_pages, 4LL << 30, (2LL << 30) - 2), true);
	check("bytes at half alone", hosted_madv_skip_allowed(true, true, false, true, 4ULL << 20,
	    2 * 1024 * 1024, min_pages, 8LL << 20, 0), false);
	check("finite huge limit", hosted_madv_skip_allowed(true, true, false, true, 4ULL << 20,
	    2 * 1024 * 1024, min_pages, inf - 1, 0), true);

	printf("MADV_SKIP_C_CHECKS=%u\n", checks);
	return 0;
}
