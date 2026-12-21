/* Copied by `wraith sdk`. What `wraith_sdk.c` uses of Windows, in place of windows.h and its macros. */

#pragma once

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

__declspec(dllimport) void *__stdcall GetProcessHeap(void);
__declspec(dllimport) void *__stdcall HeapAlloc(void *heap, unsigned long flags, size_t size);
__declspec(dllimport) int __stdcall HeapFree(void *heap, unsigned long flags, void *memory);
__declspec(dllimport) int __stdcall VirtualProtect(void *address, size_t size, unsigned long protect, unsigned long *was);
__declspec(dllimport) int __stdcall QueryPerformanceCounter(long long *count);

/* This DLL's start, which the linker gives. */
extern const char __ImageBase[];

#ifdef __cplusplus
}
#endif

#define WRAITH_PAGE_READWRITE 0x04

/* An import table's entry: a DLL it imports from. */
typedef struct {
    uint32_t names;
    uint32_t time;
    uint32_t forwarder;
    uint32_t name;
    uint32_t slots;
} Wraith_Imported;

/* In an import's name entry: it's by ordinal, with no name. */
#define WRAITH_BY_ORDINAL ((uintptr_t)1 << (sizeof(uintptr_t) * 8 - 1))

/* A DLL's import table, from its PE headers: after the signature and file header, the optional header's second data
   directory. Null if it has none. */
static inline const Wraith_Imported *wraith_imports_of(const char *base) {
    uint32_t nt = *(const uint32_t *)(base + 0x3C);
    const uint32_t *directory = (const uint32_t *)(base + nt + 24 + (sizeof(void *) == 8 ? 112 : 96) + 8);
    return directory[0] ? (const Wraith_Imported *)(base + directory[0]) : NULL;
}
