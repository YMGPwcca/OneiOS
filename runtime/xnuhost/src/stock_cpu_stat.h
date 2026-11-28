// SPDX-License-Identifier: MIT
#ifndef XH_STOCK_CPU_STAT_H
#define XH_STOCK_CPU_STAT_H
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

struct xh_stock_cpu_stat {
    uint64_t nr_periods, nr_throttled, throttled_time;
};

// cgroup v1 CPU controller counters; ignore unknown future keys.
// Strict digits/overflow/duplicates; no allocation or policy decisions.
static inline bool xh_stock_cpu_stat_parse(const char *s, struct xh_stock_cpu_stat *out)
{
    struct xh_stock_cpu_stat tmp = {0};
    unsigned seen = 0;
    while (*s) {
        const char *end = strchr(s, '\n');
        if (!end) end = s + strlen(s);
        const char *p = s;
        while (p < end && *p != ' ' && *p != '\t') p++;
        size_t len = (size_t)(p - s);
        unsigned bit = 0;
        uint64_t *target = NULL;
        if (len == 10 && !memcmp(s, "nr_periods", len)) { bit = 1; target = &tmp.nr_periods; }
        else if (len == 12 && !memcmp(s, "nr_throttled", len)) { bit = 2; target = &tmp.nr_throttled; }
        else if (len == 14 && !memcmp(s, "throttled_time", len)) { bit = 4; target = &tmp.throttled_time; }
        if (bit) {
            if (seen & bit) return false;
            while (p < end && (*p == ' ' || *p == '\t')) p++;
            if (p == end) return false;
            uint64_t n = 0;
            do {
                if (*p < '0' || *p > '9') return false;
                unsigned digit = (unsigned)(*p++ - '0');
                if (n > (UINT64_MAX - digit) / 10u) return false;
                n = n * 10u + digit;
            } while (p < end);
            *target = n;
            seen |= bit;
        }
        s = *end ? end + 1 : end;
    }
    if (seen != 7) return false;
    *out = tmp;
    return true;
}
#endif
