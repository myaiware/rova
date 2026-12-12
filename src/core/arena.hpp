#pragma once

#include <cstddef>
#include <cstdint>

namespace rova {

inline constexpr size_t kPageSize = 16384;

constexpr size_t page_round_up(size_t bytes) {
    return (bytes + kPageSize - 1) & ~(kPageSize - 1);
}

class Arena {
public:
    Arena() = default;
    ~Arena();
    Arena(const Arena&) = delete;
    Arena& operator=(const Arena&) = delete;

    bool reserve(size_t capacity);
    void* alloc(size_t size, size_t align = 16);

    template <class T>
    T* alloc_array(size_t count) {
        if (count > SIZE_MAX / sizeof(T)) {
            return nullptr;
        }
        return static_cast<T*>(alloc(sizeof(T) * count, alignof(T)));
    }

    void reset();
    bool purge();
    void release();

    uint8_t* base() const { return base_; }
    size_t capacity() const { return capacity_; }
    size_t used() const { return used_; }
    size_t high_water() const { return high_water_; }
    bool valid() const { return base_ != nullptr; }

private:
    uint8_t* base_ = nullptr;
    size_t capacity_ = 0;
    size_t used_ = 0;
    size_t high_water_ = 0;
};

}  // namespace rova
