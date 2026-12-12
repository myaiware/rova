#include "core/text.h"

#include <stddef.h>

uint32_t rova_utf8_decode(const char* s, uint32_t len, uint32_t* out_cp) {
    if (len == 0) {
        *out_cp = 0;
        return 0;
    }
    const uint8_t* p = (const uint8_t*)s;
    const uint32_t b0 = p[0];
    if (b0 < 0x80) {
        *out_cp = b0;
        return 1;
    }
    uint32_t need = 0;
    uint32_t cp = 0;
    uint32_t min = 0;
    if (b0 >= 0xC2 && b0 <= 0xDF) {
        need = 1;
        cp = b0 & 0x1F;
        min = 0x80;
    } else if (b0 >= 0xE0 && b0 <= 0xEF) {
        need = 2;
        cp = b0 & 0x0F;
        min = 0x800;
    } else if (b0 >= 0xF0 && b0 <= 0xF4) {
        need = 3;
        cp = b0 & 0x07;
        min = 0x10000;
    } else {
        *out_cp = ROVA_REPLACEMENT_CHAR;
        return 1;
    }
    if (len < need + 1) {
        *out_cp = ROVA_REPLACEMENT_CHAR;
        return 1;
    }
    for (uint32_t i = 1; i <= need; i++) {
        if ((p[i] & 0xC0) != 0x80) {
            *out_cp = ROVA_REPLACEMENT_CHAR;
            return 1;
        }
        cp = (cp << 6) | (p[i] & 0x3F);
    }
    if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
        *out_cp = ROVA_REPLACEMENT_CHAR;
        return 1;
    }
    *out_cp = cp;
    return need + 1;
}

typedef struct {
    uint32_t lo;
    uint32_t hi;
} CpRange;

static const CpRange kZeroWidth[] = {
    {0x0300, 0x036F}, {0x0483, 0x0489}, {0x0591, 0x05BD}, {0x1AB0, 0x1AFF},
    {0x1DC0, 0x1DFF}, {0x200B, 0x200F}, {0x2060, 0x2064}, {0x20D0, 0x20FF},
    {0xFE00, 0xFE0F}, {0xFE20, 0xFE2F}, {0xFEFF, 0xFEFF}, {0xE0100, 0xE01EF},
};

static const CpRange kWide[] = {
    {0x1100, 0x115F},   {0x231A, 0x231B},   {0x2329, 0x232A},   {0x23E9, 0x23EC},
    {0x23F0, 0x23F0},   {0x23F3, 0x23F3},   {0x25FD, 0x25FE},   {0x2614, 0x2615},
    {0x2648, 0x2653},   {0x267F, 0x267F},   {0x2693, 0x2693},   {0x26A1, 0x26A1},
    {0x26AA, 0x26AB},   {0x26BD, 0x26BE},   {0x26C4, 0x26C5},   {0x26CE, 0x26CE},
    {0x26D4, 0x26D4},   {0x26EA, 0x26EA},   {0x26F2, 0x26F3},   {0x26F5, 0x26F5},
    {0x26FA, 0x26FA},   {0x26FD, 0x26FD},   {0x2705, 0x2705},   {0x270A, 0x270B},
    {0x2728, 0x2728},   {0x274C, 0x274C},   {0x274E, 0x274E},   {0x2753, 0x2755},
    {0x2757, 0x2757},   {0x2795, 0x2797},   {0x27B0, 0x27B0},   {0x27BF, 0x27BF},
    {0x2B1B, 0x2B1C},   {0x2B50, 0x2B50},   {0x2B55, 0x2B55},   {0x2E80, 0x303E},
    {0x3041, 0x33FF},   {0x3400, 0x4DBF},   {0x4E00, 0x9FFF},   {0xA000, 0xA4CF},
    {0xA960, 0xA97F},   {0xAC00, 0xD7A3},   {0xF900, 0xFAFF},   {0xFE10, 0xFE19},
    {0xFE30, 0xFE6F},   {0xFF00, 0xFF60},   {0xFFE0, 0xFFE6},   {0x1F004, 0x1F004},
    {0x1F0CF, 0x1F0CF}, {0x1F18E, 0x1F18E}, {0x1F191, 0x1F19A}, {0x1F200, 0x1F251},
    {0x1F300, 0x1F64F}, {0x1F680, 0x1F6FF}, {0x1F900, 0x1F9FF}, {0x1FA70, 0x1FAFF},
    {0x20000, 0x2FFFD}, {0x30000, 0x3FFFD},
};

static bool in_ranges(const CpRange* table, size_t count, uint32_t cp) {
    size_t lo = 0;
    size_t hi = count;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2;
        if (cp < table[mid].lo) {
            hi = mid;
        } else if (cp > table[mid].hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

uint32_t rova_cp_width(uint32_t cp) {
    if (cp < 0x300) {
        return 1;
    }
    if (in_ranges(kZeroWidth, sizeof kZeroWidth / sizeof kZeroWidth[0], cp)) {
        return 0;
    }
    if (in_ranges(kWide, sizeof kWide / sizeof kWide[0], cp)) {
        return 2;
    }
    return 1;
}

uint32_t rova_utf8_display_width(const char* s, uint32_t len, uint32_t limit) {
    uint64_t sum = 0;
    uint32_t pos = 0;
    while (pos < len && sum <= limit) {
        uint32_t cp;
        pos += rova_utf8_decode(s + pos, len - pos, &cp);
        sum += rova_cp_width(cp);
    }
    return sum > (uint64_t)limit + 1 ? limit + 1 : (uint32_t)sum;
}

uint32_t rova_format_u64_grouped(uint64_t value, char* out, uint32_t cap) {
    char digits[20];
    uint32_t n = 0;
    do {
        digits[n++] = (char)('0' + value % 10);
        value /= 10;
    } while (value != 0);
    const uint32_t total = n + (n - 1) / 3;
    if (cap < total + 1) {
        return 0;
    }
    uint32_t w = 0;
    for (uint32_t i = 0; i < n; i++) {
        const uint32_t idx = n - 1 - i;
        out[w++] = digits[idx];
        if (idx % 3 == 0 && idx != 0) {
            out[w++] = ',';
        }
    }
    out[w] = '\0';
    return w;
}

uint32_t rova_format_i64(int64_t value, char* out, uint32_t cap) {
    char digits[20];
    uint32_t n = 0;
    const bool neg = value < 0;
    uint64_t mag = neg ? (uint64_t)0 - (uint64_t)value : (uint64_t)value;
    do {
        digits[n++] = (char)('0' + mag % 10);
        mag /= 10;
    } while (mag != 0);
    const uint32_t total = n + (neg ? 1 : 0);
    if (cap < total + 1) {
        return 0;
    }
    uint32_t w = 0;
    if (neg) {
        out[w++] = '-';
    }
    while (n > 0) {
        out[w++] = digits[--n];
    }
    out[w] = '\0';
    return w;
}
