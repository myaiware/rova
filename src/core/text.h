#ifndef ROVA_CORE_TEXT_H
#define ROVA_CORE_TEXT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { ROVA_REPLACEMENT_CHAR = 0xFFFD };

uint32_t rova_utf8_decode(const char* s, uint32_t len, uint32_t* out_cp);
uint32_t rova_cp_width(uint32_t cp);
uint32_t rova_utf8_display_width(const char* s, uint32_t len, uint32_t limit);
uint32_t rova_format_u64_grouped(uint64_t value, char* out, uint32_t cap);
uint32_t rova_format_i64(int64_t value, char* out, uint32_t cap);

#ifdef __cplusplus
}
#endif

#endif
