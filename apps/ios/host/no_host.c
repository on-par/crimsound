// Stands in for files.m in `blood test`, which runs on the Mac, where there is no UIKit. No test goes through it.
#include <stddef.h>
#include <stdint.h>

void crimsound_files_wish(uint32_t what, const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    (void)what; (void)a; (void)a_len; (void)b; (void)b_len;
}
