/* Copied by `wraith sdk`: `wraith_sdk.h` for every C and C++ plugin, so it's valid C and C++ alike. */

#define WRAITH_SDK_C
#include "wraith_sdk.h"

#include <string.h>

#include "wraith_windows.h"

/* Every block's alignment unless it asks for more, as `malloc`'s and the process heap's. */
#define DEFAULT_ALIGN (2 * sizeof(void *))

/* In a block's check: it's from the process heap, as it was allocated before `wraith_sdk_start`. */
#define FROM_PROCESS 0x40u

typedef struct {
    size_t size;
    uintptr_t check;
} Header;

static Wraith_Heap heap;
static Wraith_Tasks tasks;

/* Random for each process, so another's block is told apart. */
static volatile uintptr_t cookie;

/* The C library's functions, for blocks that aren't ours. */
static uintptr_t real_free, real_realloc, real_msize, real_aligned_free, real_aligned_realloc, real_aligned_msize, real_recalloc;

static uintptr_t cookie_of(void) {
    if (cookie) return cookie;
    long long now = 0;
    QueryPerformanceCounter(&now);
    uintptr_t made = (((uintptr_t)now * (uintptr_t)0x9E3779B97F4A7C15ull) ^ (uintptr_t)&now ^ (uintptr_t)&cookie) | 1;
#if defined(_MSC_VER) && !defined(__clang__)
    _InterlockedCompareExchangePointer((void *volatile *)&cookie, (void *)made, NULL);
#else
    __sync_val_compare_and_swap(&cookie, (uintptr_t)0, made);
#endif
    return cookie;
}

static unsigned log2_of(size_t x) {
    unsigned n = 0;
    while (((size_t)1 << n) < x) n++;
    return n;
}

static Header *header_of(void *memory) { return (Header *)((char *)memory - sizeof(Header)); }

/* Its alignment's log2, with FROM_PROCESS, or -1 if it isn't ours. */
static int code_of(void *memory) {
    if (!cookie) return -1;
    uintptr_t x = header_of(memory)->check ^ cookie ^ (uintptr_t)memory;
    if ((x & ~(uintptr_t)(FROM_PROCESS | 0x3F)) != 0 || (x & 0x3F) > 12) return -1;
    return (int)x;
}

void *wraith_alloc_by(size_t size, size_t alignment, uintptr_t caller) {
    if (alignment < DEFAULT_ALIGN) alignment = DEFAULT_ALIGN;
    if (alignment > 4096 || (alignment & (alignment - 1)) != 0 || size > SIZE_MAX - alignment) return NULL;
    unsigned code = log2_of(alignment);
    char *base;
    if (heap.table) {
        base = (char *)Wraith_Heap_alloc(heap, size + alignment, alignment, caller);
    } else {
        if (alignment > DEFAULT_ALIGN) return NULL;
        base = (char *)HeapAlloc(GetProcessHeap(), 0, size + alignment);
        code |= FROM_PROCESS;
    }
    if (!base) return NULL;
    void *memory = base + alignment;
    Header *h = header_of(memory);
    h->size = size;
    h->check = cookie_of() ^ (uintptr_t)memory ^ code;
    return memory;
}

void wraith_free_by(void *memory, uintptr_t caller) {
    if (!memory) return;
    int code = code_of(memory);
    if (code < 0) {
        if (real_free) ((void(__cdecl *)(void *))real_free)(memory);
        return;
    }
    Header *h = header_of(memory);
    size_t alignment = (size_t)1 << (code & 0x3F);
    size_t size = h->size;
    h->check = 0;
    char *base = (char *)memory - alignment;
    if (code & FROM_PROCESS)
        HeapFree(GetProcessHeap(), 0, base);
    else
        Wraith_Heap_free(heap, base, size + alignment, alignment, caller);
}

void *wraith_realloc_by(void *memory, size_t size, uintptr_t caller) {
    if (!memory) return wraith_alloc_by(size, DEFAULT_ALIGN, caller);
    if (size == 0) {
        wraith_free_by(memory, caller);
        return NULL;
    }
    int code = code_of(memory);
    if (code < 0) return real_realloc ? ((void *(__cdecl *)(void *, size_t))real_realloc)(memory, size) : NULL;
    Header *h = header_of(memory);
    size_t alignment = (size_t)1 << (code & 0x3F);
    if (!(code & FROM_PROCESS) && size <= SIZE_MAX - alignment && Wraith_Heap_resize(heap, (char *)memory - alignment, h->size + alignment, alignment, size + alignment, caller)) {
        h->size = size;
        return memory;
    }
    void *moved = wraith_alloc_by(size, alignment, caller);
    if (!moved) return NULL;
    memcpy(moved, memory, h->size < size ? h->size : size);
    wraith_free_by(memory, caller);
    return moved;
}

void *wraith_alloc(size_t size) { return wraith_alloc_by(size, DEFAULT_ALIGN, WRAITH_CALLER); }

void *wraith_alloc_aligned(size_t size, size_t alignment) { return wraith_alloc_by(size, alignment, WRAITH_CALLER); }

static void *calloc_by(size_t count, size_t size, uintptr_t caller) {
    if (size != 0 && count > SIZE_MAX / size) return NULL;
    void *memory = wraith_alloc_by(count * size, DEFAULT_ALIGN, caller);
    if (memory) memset(memory, 0, count * size);
    return memory;
}

void *wraith_calloc(size_t count, size_t size) { return calloc_by(count, size, WRAITH_CALLER); }

void *wraith_realloc(void *memory, size_t size) { return wraith_realloc_by(memory, size, WRAITH_CALLER); }

void wraith_free(void *memory) { wraith_free_by(memory, WRAITH_CALLER); }

size_t wraith_size(void *memory) {
    if (code_of(memory) < 0) return real_msize ? ((size_t(__cdecl *)(void *))real_msize)(memory) : (size_t)-1;
    return header_of(memory)->size;
}

void wraith_lock(Wraith_Lock *lock) { Wraith_Tasks_lock(tasks, lock, false); }

void wraith_unlock(Wraith_Lock *lock) { Wraith_Tasks_unlock(tasks, lock); }

// Replaces the C library's heap

static void *__cdecl hooked_malloc(size_t size) { return wraith_alloc_by(size, DEFAULT_ALIGN, WRAITH_CALLER); }

static void *__cdecl hooked_calloc(size_t count, size_t size) { return calloc_by(count, size, WRAITH_CALLER); }

static void *__cdecl hooked_realloc(void *memory, size_t size) { return wraith_realloc_by(memory, size, WRAITH_CALLER); }

static void __cdecl hooked_free(void *memory) { wraith_free_by(memory, WRAITH_CALLER); }

static size_t __cdecl hooked_msize(void *memory) { return wraith_size(memory); }

static void *__cdecl hooked_aligned_malloc(size_t size, size_t alignment) { return wraith_alloc_by(size, alignment, WRAITH_CALLER); }

static void __cdecl hooked_aligned_free(void *memory) {
    if (memory && code_of(memory) < 0) {
        if (real_aligned_free) ((void(__cdecl *)(void *))real_aligned_free)(memory);
        return;
    }
    wraith_free_by(memory, WRAITH_CALLER);
}

static void *__cdecl hooked_aligned_realloc(void *memory, size_t size, size_t alignment) {
    if (!memory) return wraith_alloc_by(size, alignment, WRAITH_CALLER);
    if (code_of(memory) < 0) return real_aligned_realloc ? ((void *(__cdecl *)(void *, size_t, size_t))real_aligned_realloc)(memory, size, alignment) : NULL;
    return wraith_realloc_by(memory, size, WRAITH_CALLER);
}

static size_t __cdecl hooked_aligned_msize(void *memory, size_t alignment, size_t offset) {
    if (code_of(memory) < 0) return real_aligned_msize ? ((size_t(__cdecl *)(void *, size_t, size_t))real_aligned_msize)(memory, alignment, offset) : (size_t)-1;
    return header_of(memory)->size;
}

static void *__cdecl hooked_recalloc(void *memory, size_t count, size_t size) {
    if (memory && code_of(memory) < 0) return real_recalloc ? ((void *(__cdecl *)(void *, size_t, size_t))real_recalloc)(memory, count, size) : NULL;
    if (size != 0 && count > SIZE_MAX / size) return NULL;
    size_t was = memory ? header_of(memory)->size : 0;
    char *grown = (char *)wraith_realloc_by(memory, count * size, WRAITH_CALLER);
    if (grown && count * size > was) memset(grown + was, 0, count * size - was);
    return grown;
}

typedef void (*Fn)(void);

typedef struct {
    const char *name;
    Fn ours;
    uintptr_t *real;
} Hook;

static const Hook hooks[] = {
    {"malloc", (Fn)&hooked_malloc, NULL},
    {"calloc", (Fn)&hooked_calloc, NULL},
    {"realloc", (Fn)&hooked_realloc, &real_realloc},
    {"free", (Fn)&hooked_free, &real_free},
    {"_msize", (Fn)&hooked_msize, &real_msize},
    {"_aligned_malloc", (Fn)&hooked_aligned_malloc, NULL},
    {"_aligned_free", (Fn)&hooked_aligned_free, &real_aligned_free},
    {"_aligned_realloc", (Fn)&hooked_aligned_realloc, &real_aligned_realloc},
    {"_aligned_msize", (Fn)&hooked_aligned_msize, &real_aligned_msize},
    {"_recalloc", (Fn)&hooked_recalloc, &real_recalloc},
};

/* Whether `name` starts with `prefix`, ignoring case. */
static bool starts(const char *name, const char *prefix) {
    for (; *prefix; name++, prefix++) {
        char c = *name;
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        if (c != *prefix) return false;
    }
    return true;
}

/* The C library's DLLs: the Universal CRT, its API sets, and the older ones MinGW uses. */
static bool is_crt(const char *name) { return starts(name, "ucrtbase") || starts(name, "api-ms-win-crt-heap") || starts(name, "msvcr"); }

/* Points this DLL's imports of the C library's heap at ours. `freeing` picks what frees, done first. */
static void redirect(bool freeing) {
    const char *base = __ImageBase;
    const Wraith_Imported *d = wraith_imports_of(base);
    for (; d && d->name; d++) {
        if (!d->names || !is_crt(base + d->name)) continue;
        const uintptr_t *names = (const uintptr_t *)(base + d->names);
        uintptr_t *slots = (uintptr_t *)(base + d->slots);
        for (; *names; names++, slots++) {
            if (*names & WRAITH_BY_ORDINAL) continue;
            // After the 2-byte hint
            const char *name = base + *names + 2;
            for (size_t i = 0; i < sizeof hooks / sizeof hooks[0]; i++) {
                if ((hooks[i].real != NULL) != freeing || strcmp(name, hooks[i].name) != 0) continue;
                uintptr_t ours = (uintptr_t)hooks[i].ours;
                // Started again, it's ours already
                if (*slots == ours) break;
                if (hooks[i].real) *hooks[i].real = *slots;
                unsigned long was;
                if (!VirtualProtect(slots, sizeof *slots, WRAITH_PAGE_READWRITE, &was)) break;
                *slots = ours;
                VirtualProtect(slots, sizeof *slots, was, &was);
                break;
            }
        }
    }
}

void wraith_sdk_start(Wraith_Api api) {
    cookie_of();
    tasks = Wraith_Api_tasks(api);
    heap = Wraith_Api_heap(api);
    redirect(true);
    redirect(false);
}
