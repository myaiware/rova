#include "core/arena.hpp"

#include <sys/mman.h>

namespace rova {

Arena::~Arena() { release(); }

bool Arena::reserve(size_t capacity) {
    if (base_ != nullptr || capacity == 0) {
        return false;
    }
    if (capacity > SIZE_MAX - 2 * kPageSize) {
        return false;
    }
    const size_t cap = page_round_up(capacity);
    void* raw = mmap(nullptr, cap + kPageSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (raw == MAP_FAILED) {
        return false;
    }
    const uintptr_t start = reinterpret_cast<uintptr_t>(raw);
    const uintptr_t aligned = (start + kPageSize - 1) & ~(uintptr_t(kPageSize) - 1);
    const size_t head = aligned - start;
    const size_t tail = kPageSize - head;
    if (head > 0) {
        munmap(raw, head);
    }
    if (tail > 0) {
        munmap(reinterpret_cast<void*>(aligned + cap), tail);
    }
    base_ = reinterpret_cast<uint8_t*>(aligned);
    capacity_ = cap;
    used_ = 0;
    high_water_ = 0;
    return true;
}

void* Arena::alloc(size_t size, size_t align) {
    if (base_ == nullptr || align == 0 || align > kPageSize || (align & (align - 1)) != 0) {
        return nullptr;
    }
    const size_t start = (used_ + align - 1) & ~(align - 1);
    if (start < used_ || start > capacity_ || size > capacity_ - start) {
        return nullptr;
    }
    if (size == 0) {
        return base_ + start;
    }
    used_ = start + size;
    if (used_ > high_water_) {
        high_water_ = used_;
    }
    return base_ + start;
}

void Arena::reset() { used_ = 0; }

bool Arena::purge() {
    if (base_ != nullptr && high_water_ > 0) {
        void* r = mmap(base_, page_round_up(high_water_), PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
        if (r == MAP_FAILED) {
            return false;
        }
    }
    used_ = 0;
    high_water_ = 0;
    return true;
}

void Arena::release() {
    if (base_ != nullptr) {
        munmap(base_, capacity_);
    }
    base_ = nullptr;
    capacity_ = 0;
    used_ = 0;
    high_water_ = 0;
}

}  // namespace rova
