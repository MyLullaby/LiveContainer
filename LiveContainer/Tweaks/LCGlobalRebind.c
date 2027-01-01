#include "LCGlobalRebind.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <ptrauth.h>
#include <stdlib.h>
#include <string.h>

extern kern_return_t litehook_unprotect(vm_address_t addr, vm_size_t size);
#if __arm64__
extern bool os_thread_self_tpro_is_writeable(void);
#endif

typedef struct {
    const mach_header_u *sourceHeader;
    void *replacee;
    void *strippedReplacee;
    void *replacement;
    LCGlobalRebindFilter exceptionFilter;
} LCGlobalRebindEntry;

typedef struct {
    void *key;
    void *replacement;
} LCRebindHashSlot;

typedef struct {
    LCGlobalRebindFilter filter;
    bool allowed;
} LCFilterMemoEntry;

static os_unfair_lock sRebindLock = OS_UNFAIR_LOCK_INIT;
static LCGlobalRebindEntry *sRebinds = NULL;
static uint32_t sRebindCount = 0;
static uint32_t sRebindCapacity = 0;
static uint32_t sBatchDepth = 0;
static uint32_t sPendingStart = 0;
static bool sCallbackRegistered = false;

static inline void *lcStripFunctionPointer(void *ptr) {
    if (!ptr) return NULL;
    return ptrauth_strip(ptrauth_auth_function(ptr, ptrauth_key_function_pointer, 0), ptrauth_key_function_pointer);
}

static inline size_t lcHashPointer(void *ptr) {
    uintptr_t x = (uintptr_t)ptr;
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    return (size_t)x;
}

static size_t lcNextPowerOfTwo(size_t n) {
    size_t cap = 16;
    while (cap < n) cap <<= 1;
    return cap;
}

const char *LCGlobalRebindFindImageNameWithHint(const struct mach_header *header, uint32_t *outIndex, uint32_t *tlsHint) {
    if (!header) return NULL;
    uint32_t count = _dyld_image_count();
    if (tlsHint && *tlsHint < count && _dyld_get_image_header(*tlsHint) == header) {
        uint32_t idx = *tlsHint;
        *tlsHint = idx + 1;
        if (outIndex) *outIndex = idx;
        return _dyld_get_image_name(idx);
    }
    for (uint32_t i = count; i > 0; i--) {
        uint32_t idx = i - 1;
        if (_dyld_get_image_header(idx) == header) {
            if (tlsHint) *tlsHint = idx + 1;
            if (outIndex) *outIndex = idx;
            return _dyld_get_image_name(idx);
        }
    }
    return NULL;
}

static void lcApplyEntriesToImage(const mach_header_u *mh,
                                  intptr_t slide,
                                  const char *imagePath,
                                  const LCGlobalRebindEntry *entries,
                                  uint32_t count) {
    if (!mh || !entries || count == 0) return;
#ifdef __arm64__
    if (mh->magic != MH_MAGIC_64) return;
#else
    if (mh->magic != MH_MAGIC) return;
#endif

    LCFilterMemoEntry filterMemo[16];
    uint32_t memoCount = 0;

    LCRebindHashSlot stackTable[128];
    LCRebindHashSlot *table = stackTable;
    size_t tableCap = 128;
    if (count > 64) {
        tableCap = lcNextPowerOfTwo((size_t)count * 2);
        table = (LCRebindHashSlot *)calloc(tableCap, sizeof(LCRebindHashSlot));
        if (!table) return;
    } else {
        memset(stackTable, 0, sizeof(stackTable));
    }

    size_t mask = tableCap - 1;
    uint32_t activeCount = 0;

    for (uint32_t i = 0; i < count; i++) {
        const LCGlobalRebindEntry *entry = &entries[i];
        if (mh == entry->sourceHeader || !entry->strippedReplacee) continue;

        if (entry->exceptionFilter) {
            bool foundMemo = false;
            bool allowed = false;
            for (uint32_t m = 0; m < memoCount; m++) {
                if (filterMemo[m].filter == entry->exceptionFilter) {
                    allowed = filterMemo[m].allowed;
                    foundMemo = true;
                    break;
                }
            }
            if (!foundMemo) {
                allowed = entry->exceptionFilter(mh, imagePath);
                if (memoCount < 16) {
                    filterMemo[memoCount].filter = entry->exceptionFilter;
                    filterMemo[memoCount].allowed = allowed;
                    memoCount++;
                }
            }
            if (!allowed) continue;
        }

        size_t slot = lcHashPointer(entry->strippedReplacee) & mask;
        bool duplicate = false;
        while (table[slot].key != NULL) {
            if (table[slot].key == entry->strippedReplacee) {
                // Keep first-registered replacement to match litehook and hook_dlsym ordering.
                duplicate = true;
                break;
            }
            slot = (slot + 1) & mask;
        }
        if (!duplicate) {
            table[slot].key = entry->strippedReplacee;
            table[slot].replacement = entry->replacement;
            activeCount++;
        }
    }

    if (activeCount == 0) {
        if (table != stackTable) free(table);
        return;
    }

    bool tproChecked = false;
    bool needsTPRORevert = false;
    bool hasUnprotectedPage = false;
    uintptr_t lastUnprotectedPage = 0;
    uintptr_t pageSize = (uintptr_t)vm_page_size;
    if (pageSize == 0) pageSize = 0x4000;
    uintptr_t pageMask = ~(pageSize - 1);

    const uint8_t *cmdsStart = (const uint8_t *)((uintptr_t)mh + sizeof(mach_header_u));
    const uint8_t *cmdsEnd = cmdsStart + mh->sizeofcmds;
    const uint8_t *cursor = cmdsStart;

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if ((size_t)(cmdsEnd - cursor) < sizeof(struct load_command)) break;
        const struct load_command *lcp = (const struct load_command *)cursor;
        if (lcp->cmdsize < sizeof(struct load_command) || (size_t)(cmdsEnd - cursor) < lcp->cmdsize) break;

        if (lcp->cmd == LC_SEGMENT_U && lcp->cmdsize >= sizeof(segment_command_u)) {
            const segment_command_u *segCmd = (const segment_command_u *)lcp;
            if (!strncmp(segCmd->segname, "__AUTH_CONST", sizeof(segCmd->segname)) ||
                !strncmp(segCmd->segname, "__DATA_CONST", sizeof(segCmd->segname)) ||
                !strncmp(segCmd->segname, "__DATA", sizeof(segCmd->segname))) {
                const section_u *sections = (const section_u *)(cursor + sizeof(segment_command_u));
                size_t maxSects = (lcp->cmdsize - sizeof(segment_command_u)) / sizeof(section_u);
                uint32_t nsects = segCmd->nsects < maxSects ? segCmd->nsects : (uint32_t)maxSects;

                for (uint32_t j = 0; j < nsects; j++) {
                    uint32_t sectionType = sections[j].flags & SECTION_TYPE;
                    if (sectionType != S_LAZY_SYMBOL_POINTERS && sectionType != S_NON_LAZY_SYMBOL_POINTERS) {
                        continue;
                    }
                    size_t sectionSize = (size_t)sections[j].size;
                    if (sectionSize < sizeof(void *)) continue;

                    uint8_t *sectionStart = (uint8_t *)((intptr_t)sections[j].addr + slide);
                    void **symbolPointers = (void **)sectionStart;
                    size_t ptrCount = sectionSize / sizeof(void *);
                    bool auth = !strncmp(sections[j].sectname, "__auth_got", sizeof(sections[j].sectname));

                    for (size_t k = 0; k < ptrCount; k++) {
                        void *symbolPointer = symbolPointers[k];
                        if (!symbolPointer) continue;

                        if (auth) {
                            symbolPointer = ptrauth_strip(ptrauth_auth_function(symbolPointer, ptrauth_key_function_pointer, &symbolPointers[k]), ptrauth_key_function_pointer);
                        }

                        size_t slot = lcHashPointer(symbolPointer) & mask;
                        void *replacement = NULL;
                        while (table[slot].key != NULL) {
                            if (table[slot].key == symbolPointer) {
                                replacement = table[slot].replacement;
                                break;
                            }
                            slot = (slot + 1) & mask;
                        }
                        if (!replacement) continue;

#if __arm64__
                        if (!tproChecked) {
                            tproChecked = true;
                            if (os_tpro_is_supported() && !os_thread_self_tpro_is_writeable()) {
                                os_thread_self_restrict_tpro_to_rw();
                                needsTPRORevert = true;
                            }
                        }
#endif
                        uintptr_t page = (uintptr_t)&symbolPointers[k] & pageMask;
                        if (!hasUnprotectedPage || page != lastUnprotectedPage) {
                            litehook_unprotect((vm_address_t)&symbolPointers[k], sizeof(void *));
                            lastUnprotectedPage = page;
                            hasUnprotectedPage = true;
                        }
                        if (auth) {
                            symbolPointers[k] = ptrauth_auth_and_resign(replacement, ptrauth_key_function_pointer, 0, ptrauth_key_process_independent_code, &symbolPointers[k]);
                        } else {
                            symbolPointers[k] = ptrauth_strip(replacement, ptrauth_key_function_pointer);
                        }
                    }
                }
            }
        }
        cursor += lcp->cmdsize;
    }

#if __arm64__
    if (needsTPRORevert) {
        os_thread_self_restrict_tpro_to_ro();
    }
#endif

    if (table != stackTable) free(table);
}

static void lcApplyEntriesToLoadedImages(const LCGlobalRebindEntry *entries, uint32_t count) {
    if (!entries || count == 0) return;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; i++) {
        const mach_header_u *header = (const mach_header_u *)_dyld_get_image_header(i);
        if (!header) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const char *name = _dyld_get_image_name(i);
        lcApplyEntriesToImage(header, slide, name, entries, count);
    }
}

static void lcOnDyldAddImage(const struct mach_header *mh, intptr_t slide) {
    if (!mh) return;

    LCGlobalRebindEntry stackSnapshot[64];
    LCGlobalRebindEntry *snapshot = stackSnapshot;
    uint32_t count = 0;

    os_unfair_lock_lock(&sRebindLock);
    count = sRebindCount;
    if (count > 0) {
        if (count > 64) {
            snapshot = (LCGlobalRebindEntry *)malloc(sizeof(LCGlobalRebindEntry) * count);
            if (!snapshot) {
                os_unfair_lock_unlock(&sRebindLock);
                return;
            }
        }
        memcpy(snapshot, sRebinds, sizeof(LCGlobalRebindEntry) * count);
    }
    os_unfair_lock_unlock(&sRebindLock);

    if (count == 0) return;

    static __thread uint32_t tlsHint = 0;
    const char *imagePath = LCGlobalRebindFindImageNameWithHint(mh, NULL, &tlsHint);
    if (!imagePath) {
        Dl_info info = {};
        if (dladdr(mh, &info) && info.dli_fname) {
            imagePath = info.dli_fname;
        }
    }

    lcApplyEntriesToImage((const mach_header_u *)mh, slide, imagePath, snapshot, count);

    if (snapshot != stackSnapshot) {
        free(snapshot);
    }
}

static bool lcFlushPendingLocked(void) {
    if (sPendingStart >= sRebindCount) {
        return false;
    }

    if (!sCallbackRegistered) {
        sCallbackRegistered = true;
        sPendingStart = sRebindCount;
        os_unfair_lock_unlock(&sRebindLock);
        _dyld_register_func_for_add_image(lcOnDyldAddImage);
        return true;
    }

    uint32_t start = sPendingStart;
    uint32_t count = sRebindCount - start;
    LCGlobalRebindEntry stackSnapshot[64];
    LCGlobalRebindEntry *snapshot = stackSnapshot;
    if (count > 64) {
        snapshot = (LCGlobalRebindEntry *)malloc(sizeof(LCGlobalRebindEntry) * count);
        if (!snapshot) {
            os_unfair_lock_unlock(&sRebindLock);
            return false;
        }
    }
    memcpy(snapshot, sRebinds + start, sizeof(LCGlobalRebindEntry) * count);
    sPendingStart = sRebindCount;
    os_unfair_lock_unlock(&sRebindLock);

    lcApplyEntriesToLoadedImages(snapshot, count);

    if (snapshot != stackSnapshot) {
        free(snapshot);
    }
    return true;
}

void LCGlobalRebindBeginBatch(void) {
    os_unfair_lock_lock(&sRebindLock);
    sBatchDepth++;
    os_unfair_lock_unlock(&sRebindLock);
}

void LCGlobalRebindCommitBatch(void) {
    os_unfair_lock_lock(&sRebindLock);
    if (sBatchDepth == 0) {
        os_unfair_lock_unlock(&sRebindLock);
        return;
    }
    sBatchDepth--;
    if (sBatchDepth > 0 || sPendingStart >= sRebindCount) {
        os_unfair_lock_unlock(&sRebindLock);
        return;
    }
    lcFlushPendingLocked();
}

bool LCGlobalRebindAdd(void *replacee, void *replacement, LCGlobalRebindFilter exceptionFilter) {
    if (!replacee || !replacement) return false;

    Dl_info replacementInfo = {};
    if (dladdr(replacement, &replacementInfo) == 0 || !replacementInfo.dli_fbase) {
        return false;
    }

    void *stripped = lcStripFunctionPointer(replacee);
    if (!stripped) return false;

    os_unfair_lock_lock(&sRebindLock);
    if (sRebindCount >= sRebindCapacity) {
        uint32_t newCap = sRebindCapacity == 0 ? 64 : sRebindCapacity * 2;
        LCGlobalRebindEntry *grown = (LCGlobalRebindEntry *)realloc(sRebinds, sizeof(LCGlobalRebindEntry) * newCap);
        if (!grown) {
            os_unfair_lock_unlock(&sRebindLock);
            return false;
        }
        sRebinds = grown;
        sRebindCapacity = newCap;
    }

    LCGlobalRebindEntry *entry = &sRebinds[sRebindCount++];
    entry->sourceHeader = (const mach_header_u *)replacementInfo.dli_fbase;
    entry->replacee = replacee;
    entry->strippedReplacee = stripped;
    entry->replacement = replacement;
    entry->exceptionFilter = exceptionFilter;

    if (sBatchDepth > 0) {
        os_unfair_lock_unlock(&sRebindLock);
        return true;
    }

    lcFlushPendingLocked();
    return true;
}

void *LCGlobalRebindLookupDlsym(void *symbol, const void *callerAddress) {
    if (!symbol) return NULL;
    void *stripped = lcStripFunctionPointer(symbol);
    if (!stripped) return NULL;

    LCGlobalRebindEntry stackMatches[16];
    LCGlobalRebindEntry *matches = stackMatches;
    uint32_t matchCount = 0;
    uint32_t matchCap = 16;

    os_unfair_lock_lock(&sRebindLock);
    for (uint32_t i = 0; i < sRebindCount; i++) {
        if (sRebinds[i].strippedReplacee != stripped) continue;
        if (matchCount >= matchCap) {
            uint32_t newCap = matchCap * 2;
            LCGlobalRebindEntry *grown = (matches == stackMatches)
                ? (LCGlobalRebindEntry *)malloc(sizeof(LCGlobalRebindEntry) * newCap)
                : (LCGlobalRebindEntry *)realloc(matches, sizeof(LCGlobalRebindEntry) * newCap);
            if (!grown) break;
            if (matches == stackMatches) {
                memcpy(grown, stackMatches, sizeof(LCGlobalRebindEntry) * matchCount);
            }
            matches = grown;
            matchCap = newCap;
        }
        matches[matchCount++] = sRebinds[i];
    }
    os_unfair_lock_unlock(&sRebindLock);

    if (matchCount == 0) return NULL;

    void *result = NULL;
    bool callerResolved = false;
    Dl_info caller = {};

    for (uint32_t i = 0; i < matchCount; i++) {
        const LCGlobalRebindEntry *entry = &matches[i];
        if (!entry->exceptionFilter) {
            result = entry->replacement;
            break;
        }
        if (!callerResolved) {
            callerResolved = true;
            if (!callerAddress || dladdr(callerAddress, &caller) == 0 || !caller.dli_fbase) {
                caller.dli_fbase = NULL;
            }
        }
        if (!caller.dli_fbase || caller.dli_fbase == entry->sourceHeader) continue;
        if (entry->exceptionFilter((const mach_header_u *)caller.dli_fbase, caller.dli_fname)) {
            result = entry->replacement;
            break;
        }
    }

    if (matches != stackMatches) {
        free(matches);
    }
    return result;
}
