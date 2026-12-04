/*
 * Host test of the exact 0090 production matcher (hosted_malloc_reclaim.h,
 * extracted from the patch). Basename matching only; boot-argument parsing and
 * exec argument-space accounting are checked statically in the Python driver.
 */
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "hosted_malloc_reclaim.h"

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
	static char long_name[256];
	static char long_list[256];

	check("exact", hosted_malloc_reclaim_name_match("backboardd", "backboardd"), true);
	check("basename", hosted_malloc_reclaim_name_match("backboardd", "/usr/libexec/backboardd"), true);
	check("prefix is not a match", hosted_malloc_reclaim_name_match("backboardd", "backboardd2"), false);
	check("suffix is not a match", hosted_malloc_reclaim_name_match("backboardd", "xbackboardd"), false);
	check("case sensitive", hosted_malloc_reclaim_name_match("BackBoardd", "backboardd"), false);
	check("empty name", hosted_malloc_reclaim_name_match("", ""), false);
	check("empty list", hosted_malloc_reclaim_name_match("", "backboardd"), false);
	check("no basename", hosted_malloc_reclaim_name_match("backboardd", "/usr/bin/"), false);
	check("last name", hosted_malloc_reclaim_name_match("a,b", "b"), true);
	check("empty entry", hosted_malloc_reclaim_name_match("a,,b", "b"), true);
	check("space is part of the name", hosted_malloc_reclaim_name_match("a, b", "b"), false);
	check("duplicate", hosted_malloc_reclaim_name_match("b,b", "b"), true);
	check("trailing comma", hosted_malloc_reclaim_name_match("b,", "b"), true);
	check("no slash path", hosted_malloc_reclaim_name_match("x", "x"), true);

	memset(long_name, 'n', sizeof(long_name) - 1);
	long_name[sizeof(long_name) - 1] = '\0';
	memset(long_list, 'x', sizeof(long_list) - 1);
	long_list[sizeof(long_list) - 1] = '\0';
	memcpy(long_list, long_name, strlen(long_name));
	check("255-byte exact", hosted_malloc_reclaim_name_match(long_list, long_name), true);
	check("255-byte prefix", hosted_malloc_reclaim_name_match(long_list, "nnn"), false);

	printf("MALLOC_RECLAIM_C_CHECKS=%u\n", checks);
	return 0;
}
