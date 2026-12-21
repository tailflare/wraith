// Copied by `wraith sdk`, unless the build keeps the C++ library's: every `new` and `delete` on the plugin's heap.

#include <cstdlib>
#include <new>

#include "wraith_sdk.h"

#if defined(__cpp_exceptions) || defined(_CPPUNWIND)
#  define WRAITH_THROWS 1
#else
#  define WRAITH_THROWS 0
#endif

static void *allocated(std::size_t size, std::size_t alignment, std::uintptr_t caller) {
    for (;;) {
        if (void *memory = wraith_alloc_by(size, alignment, caller)) return memory;
        std::new_handler handler = std::get_new_handler();
        if (!handler) {
#if WRAITH_THROWS
            throw std::bad_alloc();
#else
            std::abort();
#endif
        }
        handler();
    }
}

static constexpr std::size_t plain = __STDCPP_DEFAULT_NEW_ALIGNMENT__;

void *operator new(std::size_t size) { return allocated(size, plain, WRAITH_CALLER); }
void *operator new[](std::size_t size) { return allocated(size, plain, WRAITH_CALLER); }
void *operator new(std::size_t size, std::align_val_t alignment) { return allocated(size, static_cast<std::size_t>(alignment), WRAITH_CALLER); }
void *operator new[](std::size_t size, std::align_val_t alignment) { return allocated(size, static_cast<std::size_t>(alignment), WRAITH_CALLER); }

void *operator new(std::size_t size, const std::nothrow_t &) noexcept { return wraith_alloc_by(size, plain, WRAITH_CALLER); }
void *operator new[](std::size_t size, const std::nothrow_t &) noexcept { return wraith_alloc_by(size, plain, WRAITH_CALLER); }
void *operator new(std::size_t size, std::align_val_t alignment, const std::nothrow_t &) noexcept { return wraith_alloc_by(size, static_cast<std::size_t>(alignment), WRAITH_CALLER); }
void *operator new[](std::size_t size, std::align_val_t alignment, const std::nothrow_t &) noexcept { return wraith_alloc_by(size, static_cast<std::size_t>(alignment), WRAITH_CALLER); }

void operator delete(void *memory) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete[](void *memory) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete(void *memory, std::align_val_t) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete[](void *memory, std::align_val_t) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete(void *memory, std::size_t) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete[](void *memory, std::size_t) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete(void *memory, std::size_t, std::align_val_t) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete[](void *memory, std::size_t, std::align_val_t) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete(void *memory, const std::nothrow_t &) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete[](void *memory, const std::nothrow_t &) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete(void *memory, std::align_val_t, const std::nothrow_t &) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
void operator delete[](void *memory, std::align_val_t, const std::nothrow_t &) noexcept { wraith_free_by(memory, WRAITH_CALLER); }
