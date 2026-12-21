/* Copied by `wraith sdk`. A C or C++ plugin's heap and locks, counted for it and traced to the code that asked. */

#pragma once

#include <stddef.h>
#include <stdint.h>

#if defined(__cplusplus) && !defined(WRAITH_SDK_C)
#  include "wraith.hpp"
typedef Wraith::Api wraith_api_t;
typedef Wraith::Lock wraith_lock_t;
#else
#  include "wraith.h"
typedef Wraith_Api wraith_api_t;
typedef Wraith_Lock wraith_lock_t;
#endif

#if defined(_MSC_VER) && !defined(__clang__)
#  include <intrin.h>
#  define WRAITH_CALLER ((uintptr_t)_ReturnAddress())
#else
#  define WRAITH_CALLER ((uintptr_t)__builtin_return_address(0))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Call first in `start`. `malloc`, the rest of the C library's heap and `new` then use the plugin's heap. */
void wraith_sdk_start(wraith_api_t api);

void *wraith_alloc(size_t size);

/* `alignment` is a power of two up to 4096. */
void *wraith_alloc_aligned(size_t size, size_t alignment);

void *wraith_calloc(size_t count, size_t size);
void *wraith_realloc(void *memory, size_t size);
void wraith_free(void *memory);

/* What it was asked for. */
size_t wraith_size(void *memory);

/* Traced to `caller`, a return address, for wrappers like `new`. */
void *wraith_alloc_by(size_t size, size_t alignment, uintptr_t caller);
void *wraith_realloc_by(void *memory, size_t size, uintptr_t caller);
void wraith_free_by(void *memory, uintptr_t caller);

/* Suspends the task while another has `lock`, or blocks a thread that isn't a task. */
void wraith_lock(wraith_lock_t *lock);
void wraith_unlock(wraith_lock_t *lock);

#ifdef __cplusplus
}

namespace wraith {

/* A lock for `std::lock_guard` and `std::unique_lock`. */
class Mutex {
public:
    Mutex() = default;
    Mutex(const Mutex &) = delete;
    Mutex &operator=(const Mutex &) = delete;

    void lock() { wraith_lock(&lock_); }
    void unlock() { wraith_unlock(&lock_); }

private:
    wraith_lock_t lock_{};
};

}
#endif
