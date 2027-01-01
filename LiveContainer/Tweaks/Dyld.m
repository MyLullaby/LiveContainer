//
//  Dyld.m
//  LiveContainer
//
//  Created by s s on 2025/2/7.
//
#include <dlfcn.h>
#include <os/lock.h>
#include <stdlib.h>
#include <pthread.h>
#include <sys/mman.h>
#import "../../litehook/src/litehook.h"
#import "LCGlobalRebind.h"
#import "LCMachOUtils.h"
#import "LCDebugLog.h"
#include "mach_excServer.h"
#import "../utils.h"
#import "../dyld_bypass_validation.h"
@import Darwin;
@import Foundation;
@import MachO;

typedef uint32_t dyld_platform_t;

typedef struct {
    dyld_platform_t platform;
    uint32_t        version;
} dyld_build_version_t;

uint32_t lcImageIndex = 0;
uint32_t appMainImageIndex = 0;
void* appExecutableHandle = 0;
bool hookedDlopen = false;
bool tweakLoaderLoaded = false;
bool appExecutableFileTypeOverwritten = false;
const char* lcMainBundlePath = NULL;

void* (*orig_dlopen)(const char *path, int mode) = dlopen;
void* (*orig_dlsym)(void * __handle, const char * __symbol) = dlsym;
uint32_t (*orig_dyld_image_count)(void) = _dyld_image_count;
const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index) = _dyld_get_image_header;
intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t image_index) = _dyld_get_image_vmaddr_slide;
const char* (*orig_dyld_get_image_name)(uint32_t image_index) = _dyld_get_image_name;
int (*orig_fcntl)(int fildes, int cmd, void *param) = 0;

uint32_t guestAppSdkVersion = 0;
uint32_t guestAppSdkVersionSet = 0;
bool (*orig_dyld_program_sdk_at_least)(void* dyldPtr, dyld_build_version_t version);
uint32_t (*orig_dyld_get_program_sdk_version)(void* dyldPtr);

mach_port_t excPort;
void *exception_handler(void *unused);

static void ensureBreakpointExceptionHandler(void) {
    if (excPort) return;

    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &excPort);
    mach_port_insert_right(mach_task_self(), excPort, excPort, MACH_MSG_TYPE_MAKE_SEND);
    pthread_t thread;
    pthread_create(&thread, NULL, exception_handler, NULL);
}

static const struct mach_header *guestMainHeader;
static char *guestBundleRoot;
static bool filterLoadedImages;
static os_unfair_lock sGuestHeaderPatchLock = OS_UNFAIR_LOCK_INIT;

// cryptid is only written while it is 0, so re-processing an image is a no-op.
static void LCPatchGuestImageInMemory(const struct mach_header *header, bool patchExecutableFiletype) {
    os_unfair_lock_lock(&sGuestHeaderPatchLock);
    if (!filterLoadedImages || !header || header->magic != MH_MAGIC_64 ||
        (patchExecutableFiletype && appExecutableFileTypeOverwritten)) {
        os_unfair_lock_unlock(&sGuestHeaderPatchLock);
        return;
    }

    struct mach_header_64 *appImageMachOHeader = (struct mach_header_64 *)header;
    const uint8_t *cmdsStart = (const uint8_t *)(appImageMachOHeader + 1);
    const uint8_t *cmdsEnd = cmdsStart + appImageMachOHeader->sizeofcmds;
    const uint8_t *cursor = cmdsStart;

    uint64_t minExecOffset = UINT64_MAX;
    uint32_t *cryptidPtr = NULL;

    for (uint32_t i = 0; i < appImageMachOHeader->ncmds; i++) {
        if ((size_t)(cmdsEnd - cursor) < sizeof(struct load_command)) {
            break;
        }
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmdsize < sizeof(struct load_command) || (size_t)(cmdsEnd - cursor) < cmd->cmdsize) {
            break;
        }

        if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__TEXT", sizeof(seg->segname)) == 0) {
                const struct section_64 *sections = (const struct section_64 *)(cursor + sizeof(struct segment_command_64));
                size_t maxSects = (cmd->cmdsize - sizeof(struct segment_command_64)) / sizeof(struct section_64);
                uint32_t nsects = seg->nsects < maxSects ? seg->nsects : (uint32_t)maxSects;
                for (uint32_t j = 0; j < nsects; j++) {
                    if (sections[j].size > 0 &&
                        (sections[j].flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS))) {
                        if (sections[j].offset < minExecOffset) {
                            minExecOffset = sections[j].offset;
                        }
                    }
                }
            }
        } else if (cmd->cmd == LC_ENCRYPTION_INFO_64 && cmd->cmdsize >= sizeof(struct encryption_info_command_64)) {
            struct encryption_info_command_64 *enc = (struct encryption_info_command_64 *)cursor;
            cryptidPtr = &enc->cryptid;
        } else if (cmd->cmd == LC_ENCRYPTION_INFO && cmd->cmdsize >= sizeof(struct encryption_info_command)) {
            struct encryption_info_command *enc = (struct encryption_info_command *)cursor;
            cryptidPtr = &enc->cryptid;
        }

        cursor += cmd->cmdsize;
    }

    uintptr_t pageSize = (uintptr_t)vm_page_size;
    if (pageSize == 0) {
        pageSize = 0x4000;
    }

    uintptr_t cryptidPageStart = 0;
    bool canPatchCryptid = false;
    if (cryptidPtr != NULL && *cryptidPtr == 0) {
        uintptr_t cryptidRelOffset = (uintptr_t)cryptidPtr - (uintptr_t)appImageMachOHeader;
        cryptidPageStart = cryptidRelOffset & ~(pageSize - 1);
        if ((uint64_t)(cryptidPageStart + pageSize) <= minExecOffset) {
            canPatchCryptid = true;
        }
    }

    bool cryptidOnFirstPage = canPatchCryptid && cryptidPageStart == 0;
    bool fixupFiletype = patchExecutableFiletype && !appExecutableFileTypeOverwritten;
    if (fixupFiletype && (uint64_t)pageSize > minExecOffset) {
        NSLog(@"[LC] skipped appImageMachOHeader patch: minExecOffset=0x%llx pageSize=0x%lx",
              (unsigned long long)minExecOffset, (unsigned long)pageSize);
        LCDebugLog(@"Dyld", @"skipped main header patch minExecOffset=0x%llx pageSize=0x%lx",
                   (unsigned long long)minExecOffset, (unsigned long)pageSize);
    } else if ((fixupFiletype || cryptidOnFirstPage) && (uint64_t)pageSize <= minExecOffset) {
        kern_return_t kret = builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, pageSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
        if (kret != KERN_SUCCESS) {
            kret = builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, pageSize, false, PROT_READ | PROT_WRITE);
        }
        if (kret != KERN_SUCCESS) {
            if (patchExecutableFiletype) {
                NSLog(@"[LC] failed to change appImageMachOHeader to rw: %d", kret);
                LCDebugLog(@"Dyld", @"failed to change main header to rw kret=%d pageSize=0x%lx minExecOffset=0x%llx",
                           kret, (unsigned long)pageSize, (unsigned long long)minExecOffset);
            }
        } else {
            if (patchExecutableFiletype) NSLog(@"[LC] changed appImageMachOHeader to rw");
            bool cryptidPatched = false;
            if (fixupFiletype) {
                appImageMachOHeader->filetype = MH_EXECUTE;
                appImageMachOHeader->flags |= MH_PIE;
                appImageMachOHeader->flags &= ~MH_NO_REEXPORTED_DYLIBS;
            }
            if (cryptidOnFirstPage) {
                *cryptidPtr = 1;
                canPatchCryptid = false;
                cryptidPatched = true;
            }
            kern_return_t restoreRet = builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, pageSize, false, PROT_READ);
            if (restoreRet != KERN_SUCCESS) {
                NSLog(@"[LC] failed to restore appImageMachOHeader to ro: %d", restoreRet);
            }
            if (patchExecutableFiletype) {
                LCDebugLog(@"Dyld", @"patched main header filetype=%u cryptidPatched=%d restoreRet=%d",
                           appImageMachOHeader->filetype, cryptidPatched, restoreRet);
            }
        }
    }

    if (canPatchCryptid && cryptidPageStart > 0) {
        vm_address_t cryptidPageAddr = (vm_address_t)((uintptr_t)appImageMachOHeader + cryptidPageStart);
        kern_return_t kret = builtin_vm_protect(mach_task_self(), cryptidPageAddr, pageSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
        if (kret == KERN_SUCCESS) {
            *cryptidPtr = 1;
            kern_return_t restoreRet = builtin_vm_protect(mach_task_self(), cryptidPageAddr, pageSize, false, PROT_READ);
            if (restoreRet != KERN_SUCCESS) {
                NSLog(@"[LC] failed to restore cryptid page to ro: %d", restoreRet);
            }
        }
    }

    if (patchExecutableFiletype) {
        appExecutableFileTypeOverwritten = true;
    }
    os_unfair_lock_unlock(&sGuestHeaderPatchLock);
}

void LCPatchGuestMachOHeaderInMemory(void) {
    LCPatchGuestImageInMemory(guestMainHeader, true);
}

static NSSet<NSString *> *hiddenPluginPaths;
static const char *guestExecutablePath;
static bool guestImageLoaded;
static const mach_header_u *rebinderImage;

static const char *imagePathWithoutPrivatePrefix(const char *path) {
    return !strncmp(path, "/private/", 9) ? path + 8 : path;
}

static bool shouldFilterImageAPIs(const mach_header_u *header, const char *imagePath) {
    // The rebinder must enumerate real images to install hooks on later libraries.
    return header != rebinderImage;
}

static void LCSetGuestBundleRootFromExecutablePath(void) {
    free(guestBundleRoot);
    guestBundleRoot = NULL;
    if (!guestExecutablePath) return;
    char *copy = strdup(guestExecutablePath);
    if (!copy) return;
    const char *dir = imagePathWithoutPrivatePrefix(dirname(copy));
    size_t length = strlen(dir);
    char *root = malloc(length + 2);
    if (root) {
        memcpy(root, dir, length);
        root[length] = '/';
        root[length + 1] = '\0';
        guestBundleRoot = root;
    }
    free(copy);
}

void LCSetGuestExecutablePath(const char *path) {
    char *resolved = realpath(path, NULL);
    if (!resolved) resolved = strdup(path);
    // The bootstrap calls this again with the same path after add-image notifications
    // are registered; keep the existing pointers so callbacks cannot see freed memory.
    if (guestExecutablePath && resolved && !strcmp(guestExecutablePath, resolved)) {
        free(resolved);
        return;
    }
    free((void *)guestExecutablePath);
    guestExecutablePath = resolved;
    LCSetGuestBundleRootFromExecutablePath();
}

// Guest images are the main executable and the frameworks/dylibs embedded in its bundle.
static bool LCIsGuestBundleImagePath(const char *path) {
    if (!guestBundleRoot || !path) return false;
    return !strncmp(path, guestBundleRoot, strlen(guestBundleRoot));
}

typedef struct {
    const struct mach_header *header;
    intptr_t slide;
    const char *name;
    bool hidden;
} LCLoadedImage;

static LCLoadedImage *loadedImages;
static uint32_t loadedImageCount;
static uint32_t loadedImageCapacity;
static LCLoadedImage *visibleImages;
static uint32_t visibleImageCount;
static uint32_t visibleImageCapacity;
static bool deferVisibleRebuild;
static const struct mach_header *hostMainHeader;
static pthread_mutex_t imageRecordsLock = PTHREAD_MUTEX_INITIALIZER;

static void ensureVisibleImageCapacity(uint32_t needed) {
    if (needed <= visibleImageCapacity) return;
    uint32_t newCap = visibleImageCapacity == 0 ? 512 : visibleImageCapacity;
    while (newCap < needed) newCap *= 2;
    LCLoadedImage *updated = realloc(visibleImages, newCap * sizeof(LCLoadedImage));
    if (!updated) abort();
    visibleImages = updated;
    visibleImageCapacity = newCap;
}

// Called only when dyld adds/removes an image, never during an app's image queries.
static void rebuildVisibleImages(void) {
    ensureVisibleImageCapacity(loadedImageCount);
    visibleImageCount = 0;
    LCLoadedImage guest = {};
    for (uint32_t i = 0; i < loadedImageCount; i++) {
        if (loadedImages[i].header == guestMainHeader) { guest = loadedImages[i]; break; }
    }
    for (uint32_t i = 0; i < loadedImageCount; i++) {
        LCLoadedImage image = loadedImages[i];
        if (filterLoadedImages && image.header == guestMainHeader) continue;
        if (filterLoadedImages && image.header == hostMainHeader && guest.header) image = guest;
        else if (filterLoadedImages && image.hidden) continue;
        visibleImages[visibleImageCount++] = image;
    }
}

static void guestImageAdded(const struct mach_header *header, intptr_t slide) {
    static __thread uint32_t tlsHint = 0;
    uint32_t index = 0;
    const char *name = LCGlobalRebindFindImageNameWithHint(header, &index, &tlsHint);
    if (!name) return;
    bool isSystemImage = (strncmp(name, "/System/", 8) == 0 || strncmp(name, "/usr/lib/", 9) == 0);
    // Resolve once at the load boundary, including aliases used by dlopen.
    char resolved[PATH_MAX];
    const char *path = isSystemImage ? name : imagePathWithoutPrivatePrefix(realpath(name, resolved) ?: name);
    bool isGuest = !isSystemImage && guestExecutablePath && !strcmp(path, imagePathWithoutPrivatePrefix(guestExecutablePath));
    bool hidden = false;
    if (!isSystemImage && filterLoadedImages && header != hostMainHeader) {
        const char *host = imagePathWithoutPrivatePrefix(lcMainBundlePath);
        size_t hostLength = strlen(host);
        hidden = (!strncmp(path, host, hostLength) && path[hostLength] == '/') || strstr(path, "/procursus/") != NULL;
        if (!hidden && hiddenPluginPaths.count > 0) {
            hidden = [hiddenPluginPaths containsObject:@(path)] ||
                     [hiddenPluginPaths containsObject:@(imagePathWithoutPrivatePrefix(name))];
        }
    }
    LCLoadedImage image = {header, slide, name, hidden};
    pthread_mutex_lock(&imageRecordsLock);
    if (isGuest) {
        guestMainHeader = header;
        appMainImageIndex = index;
        guestImageLoaded = true;
    }
    uint32_t slot = 0;
    while (slot < loadedImageCount && loadedImages[slot].header != header) slot++;
    bool isNewSlot = (slot == loadedImageCount);
    if (isNewSlot) {
        if (loadedImageCount >= loadedImageCapacity) {
            uint32_t newCap = loadedImageCapacity == 0 ? 512 : loadedImageCapacity * 2;
            LCLoadedImage *updated = realloc(loadedImages, newCap * sizeof(LCLoadedImage));
            if (!updated) abort();
            loadedImages = updated;
            loadedImageCapacity = newCap;
        }
        loadedImageCount++;
    }
    loadedImages[slot] = image;
    if (!deferVisibleRebuild) {
        if (isNewSlot && !isGuest && header != hostMainHeader) {
            if (!filterLoadedImages || !hidden) {
                ensureVisibleImageCapacity(visibleImageCount + 1);
                visibleImages[visibleImageCount++] = image;
            }
        } else {
            rebuildVisibleImages();
        }
    }
    pthread_mutex_unlock(&imageRecordsLock);
    // Add-image notifications precede embedded framework/dylib initializers, so a
    // self-check reading LC_ENCRYPTION_INFO already sees the App Store cryptid.
    // Leave the guest main executable's page-0 patch (MH_EXECUTE + cryptid) to the
    // single-pass LCPatchGuestMachOHeaderInMemory() path; a prior cryptid-only
    // VM_PROT_COPY + PROT_READ pass on page 0 breaks the later MH_EXECUTE re-protect
    // on iOS 27 TXM and leaves the main executable as MH_DYLIB.
    if (!isSystemImage && filterLoadedImages && !hidden && !isGuest && LCIsGuestBundleImagePath(path)) {
        LCPatchGuestImageInMemory(header, false);
    }
}

static void guestImageRemoved(const struct mach_header *header, intptr_t slide) {
    pthread_mutex_lock(&imageRecordsLock);
    for (uint32_t i = 0; i < loadedImageCount; i++) {
        if (loadedImages[i].header != header) continue;
        memmove(loadedImages + i, loadedImages + i + 1, (loadedImageCount - i - 1) * sizeof(LCLoadedImage));
        loadedImageCount--;
        break;
    }
    if (header == guestMainHeader) { guestMainHeader = NULL; guestImageLoaded = false; }
    rebuildVisibleImages();
    pthread_mutex_unlock(&imageRecordsLock);
}

static LCLoadedImage visibleImageAtIndex(uint32_t index) {
    pthread_mutex_lock(&imageRecordsLock);
    LCLoadedImage image = index < visibleImageCount ? visibleImages[index] : (LCLoadedImage){};
    bool isGuest = filterLoadedImages && image.header && image.header == guestMainHeader;
    pthread_mutex_unlock(&imageRecordsLock);
    // No dyld calls while holding the records lock: load notifications hold dyld's lock.
    if (isGuest && !appExecutableFileTypeOverwritten) {
        LCPatchGuestMachOHeaderInMemory();
    }
    return image;
}

void* hook_dlsym(void * __handle, const char * __symbol) {
    if(__handle == (void*)RTLD_MAIN_ONLY) {
        if (!guestImageLoaded) return orig_dlsym(__handle, __symbol);
        if(strcmp(__symbol, MH_EXECUTE_SYM) == 0) {
            if(!appExecutableFileTypeOverwritten) {
                LCPatchGuestMachOHeaderInMemory();
            }
            return (void*)guestMainHeader;
        }
        // Constructors run before dlopen returns the executable handle.
        __handle = appExecutableHandle ?: RTLD_DEFAULT;
    } else if (__handle != (void*)RTLD_SELF && __handle != (void*)RTLD_NEXT) {
        void* ans = orig_dlsym(__handle, __symbol);
        if(!ans) {
            return 0;
        }
        void *rebound = LCGlobalRebindLookupDlsym(ans, __builtin_return_address(0));
        if (rebound) {
            return rebound;
        }
        for(int i = 0; i < gRebindCount; i++) {
            global_rebind rebind = gRebinds[i];
            if(ans == rebind.replacee) {
                if (rebind.exceptionFilter) {
                    Dl_info caller = {};
                    if (!dladdr(__builtin_return_address(0), &caller) ||
                        !caller.dli_fbase || caller.dli_fbase == rebind.sourceHeader ||
                        !rebind.exceptionFilter(caller.dli_fbase)) continue;
                }
                return rebind.replacement;
            }
        }
        return ans;
    }
    
    __attribute__((musttail)) return orig_dlsym(__handle, __symbol);
}

uint32_t hook_dyld_image_count(void) {
    pthread_mutex_lock(&imageRecordsLock);
    uint32_t count = visibleImageCount;
    pthread_mutex_unlock(&imageRecordsLock);
    return count;
}

const struct mach_header* hook_dyld_get_image_header(uint32_t image_index) {
    return visibleImageAtIndex(image_index).header;
}

intptr_t hook_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    return visibleImageAtIndex(image_index).slide;
}

const char* hook_dyld_get_image_name(uint32_t image_index) {
    return visibleImageAtIndex(image_index).name;
}

void* getDSCAddr(void) {
    task_dyld_info_data_t dyldInfo;
    
    uint32_t count = TASK_DYLD_INFO_COUNT;
    task_info(mach_task_self_, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    struct dyld_all_image_infos *infos = (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
    return (void*)infos->sharedCacheBaseAddress;
}

void* getCachedSymbol(NSString* symbolName, mach_header_u* header) {
    NSDictionary* symbolOffsetDict = [NSUserDefaults.lcSharedDefaults objectForKey:@"symbolOffsetCache"][symbolName];
    if(!symbolOffsetDict) {
        return NULL;
    }
    NSData* cachedSymbolUUID = symbolOffsetDict[@"uuid"];
    if(!cachedSymbolUUID) {
        return NULL;
    }
    const uint8_t* uuid = LCGetMachOUUID(header);
    if(!uuid || memcmp(uuid, [cachedSymbolUUID bytes], 16)) {
        return NULL;
    }
    
    return (void*)header + [symbolOffsetDict[@"offset"] unsignedLongLongValue];
}

void saveCachedSymbol(NSString* symbolName, mach_header_u* header, uint64_t offset) {
    NSMutableDictionary* allSymbolOffsetDict = [[NSUserDefaults.lcSharedDefaults objectForKey:@"symbolOffsetCache"] mutableCopy];
    if(!allSymbolOffsetDict) {
        allSymbolOffsetDict = [[NSMutableDictionary alloc] init];
    }
    
    allSymbolOffsetDict[symbolName] = @{
        @"uuid": [NSData dataWithBytes:LCGetMachOUUID(header) length:16],
        @"offset": @(offset),
    };
    [NSUserDefaults.lcSharedDefaults setObject:allSymbolOffsetDict forKey:@"symbolOffsetCache"];
}

bool hook_dyld_program_sdk_at_least(void* dyldApiInstancePtr, dyld_build_version_t version) {
    // we are targeting ios, so we hard code 2
    if(version.platform == 0xffffffff){
        return version.version <= guestAppSdkVersionSet;
    } else if (version.platform != 1){
        return version.version <= guestAppSdkVersion;
    } else {
        return false;
    }
}

uint32_t hook_dyld_get_program_sdk_version(void* dyldApiInstancePtr) {
    return guestAppSdkVersion;
}


bool performHookDyldApi(const char* functionName, uint32_t adrpOffset, void** origFunction, void* hookFunction) {
    
    uint32_t* baseAddr = dlsym(RTLD_DEFAULT, functionName);
    assert(baseAddr != 0);
    uint32_t* adrpInstPtr = baseAddr + adrpOffset;

    // find the following instruction pattern: 1 adrp + 2 ldr
    // adrp    x8, 0x1e6cf0000
    // ldr     x0, [x8, #0x30]  {dyld4::gAPIs}
    // ldr     x16, [x0]
    
    static long adrpExtraOffset = -1;
    if(adrpExtraOffset == -1) {
        // let't hope the function is not longer than 200 instructions
        uint32_t* end = baseAddr + 200;
        for(uint32_t* cur = adrpInstPtr;cur < end;++cur) {
            if ((*cur & 0x9f000000) != 0x90000000) {
                continue;
            }
            if ((*(cur+1) & 0xFFC00000) != 0xF9400000) {
                continue;
            }
            if ((*(cur+2) & 0xFFC00000) != 0xF9400000) {
                continue;
            }
            adrpExtraOffset = cur - adrpInstPtr;
            break;
        }
        assert(adrpExtraOffset != -1);
    }
    
    adrpInstPtr += adrpExtraOffset;

    void* gdyldPtr = (void*)aarch64_emulate_adrp_ldr(*adrpInstPtr, *(adrpInstPtr + 1), (uint64_t)adrpInstPtr);
    
    assert(gdyldPtr != 0);
    assert(*(void**)gdyldPtr != 0);
    void* vtablePtr = **(void***)gdyldPtr;
    
    void* vtableFunctionPtr = 0;
    uint32_t* movInstPtr = adrpInstPtr + 6;

    if((*movInstPtr & 0x7F800000) == 0x52800000) {
        // arm64e, mov imm + add + ldr
        uint32_t imm16 = (*movInstPtr & 0x1FFFE0) >> 5;
        vtableFunctionPtr = vtablePtr + imm16;
    } else if ((*movInstPtr & 0xFFE00C00) == 0xF8400C00) {
        // arm64e, ldr immediate Pre-index 64bit
        uint32_t imm9 = (*movInstPtr & 0x1FF000) >> 12;
        vtableFunctionPtr = vtablePtr + imm9;
    } else {
        // arm64
        uint32_t* ldrInstPtr2 = adrpInstPtr + 3;
        assert((*ldrInstPtr2 & 0xBFC00000) == 0xB9400000);
        uint32_t size2 = (*ldrInstPtr2 & 0xC0000000) >> 30;
        uint32_t imm12_2 = (*ldrInstPtr2 & 0x3FFC00) >> 10;
        vtableFunctionPtr = vtablePtr + (imm12_2 << size2);
    }

    
    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *origFunction = (void*)*(void**)vtableFunctionPtr;
    *(uint64_t*)vtableFunctionPtr = (uint64_t)hookFunction;
    builtin_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_ro();
    }
    return true;
}

bool initGuestSDKVersionInfo(void) {
    void* dyldBase = getDyldBase();
    // it seems Apple is constantly changing findVersionSetEquivalent's signature so we directly search sVersionMap instead
    uint32_t* versionMapPtr = getCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase);
    // check if the cached pointer is valid in case dyld is swapped by Dopamine. #1454
    if(!versionMapPtr || versionMapPtr[0] != 0x07db0901) {
#if !TARGET_OS_SIMULATOR
        const char* dyldPath = "/usr/lib/dyld";
#else
        const char* dyldPath = "/usr/lib/dyld_sim";
#endif
        uint64_t offset = 0;
        if(@available(iOS 27.0, *)) {
            offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld311sVersionMapE");
        } else {
            offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld3L11sVersionMapE");
        }
        assert(offset);
        versionMapPtr = dyldBase + offset;
        saveCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase, offset);
    }
    
    assert(versionMapPtr);
    // however sVersionMap's struct size is also unknown, but we can figure it out
    // we assume the size is 10K so we won't need to change this line until maybe iOS 40
    uint32_t* versionMapEnd = versionMapPtr + 2560;
    // ensure the first is versionSet and the third is iOS version (5.0.0)
    assert(versionMapPtr[0] == 0x07db0901 && versionMapPtr[2] == 0x00050000);
    // get struct size. we assume size is smaller then 128. appearently Apple won't have so many platforms
    uint32_t size = 0;
    for(int i = 1; i < 128; ++i) {
        // find the next versionSet (for 6.0.0)
        if(versionMapPtr[i] == 0x07dc0901) {
            size = i;
            break;
        }
    }
    assert(size);
    
    NSOperatingSystemVersion currentVersion = [[NSProcessInfo processInfo] operatingSystemVersion];
    uint32_t maxVersion = ((uint32_t)currentVersion.majorVersion << 16) | ((uint32_t)currentVersion.minorVersion << 8);
    
    uint32_t candidateVersion = 0;
    uint32_t candidateVersionEquivalent = 0;
    uint32_t newVersionSetVersion = 0;
    for(uint32_t* nowVersionMapItem = versionMapPtr; nowVersionMapItem < versionMapEnd; nowVersionMapItem += size) {
        newVersionSetVersion = nowVersionMapItem[2];
        if (newVersionSetVersion > guestAppSdkVersion) { break; }
        candidateVersion = newVersionSetVersion;
        candidateVersionEquivalent = nowVersionMapItem[0];
        if(newVersionSetVersion >= maxVersion) { break; }
    }
    
    if (newVersionSetVersion == 0xffffffff && candidateVersion == 0) {
        candidateVersionEquivalent = newVersionSetVersion;
    }

    guestAppSdkVersionSet = candidateVersionEquivalent;
    
    return true;
}

#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
void DyldHookLoadableIntoProcess(void) {
    uint32_t *patchAddr = (uint32_t *)litehook_find_symbol(getDyldBase(), "__ZNK6mach_o6Header19loadableIntoProcessENS_8PlatformE7CStringb");
    size_t patchSize = sizeof(uint32_t[2]);

    kern_return_t kret;
    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    assert(kret == KERN_SUCCESS);

    patchAddr[0] = 0xD2800020; // mov x0, #1
    patchAddr[1] = 0xD65F03C0; // ret

    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_EXEC);
    assert(kret == KERN_SUCCESS);
}
#endif

void DyldHooksInit(bool hideLiveContainer, bool hookDlopen, uint32_t spoofSDKVersion) {
    // iterate through loaded images and find LiveContainer it self
    int imageCount = _dyld_image_count();
    for(int i = 0; i < imageCount; ++i) {
        const struct mach_header* currentImageHeader = _dyld_get_image_header(i);
        if(currentImageHeader->filetype == MH_EXECUTE) {
            lcImageIndex = i;
            break;
        }
    }
    
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation;
    } else {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation;
    }
    lcMainBundlePath = strdup(@(lcMainBundlePath).stringByResolvingSymlinksInPath.fileSystemRepresentation);
    orig_dyld_get_image_header = _dyld_get_image_header;
    LCSetGuestExecutablePath(NSBundle.mainBundle.executablePath.fileSystemRepresentation);
    
    // hook dlsym to solve RTLD_MAIN_ONLY, hook other functions to hide LiveContainer itself
    LCGlobalRebindAdd((void *)dlsym, (void *)hook_dlsym, NULL);
    if(hideLiveContainer) {
        // Keep real paths intact: Bundle/Core Data and dependency resolution need them.
        NSString *guestPath = NSBundle.mainBundle.bundlePath;
        NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfFile:[guestPath stringByAppendingPathComponent:@"LCPluginManifest.plist"]];
        NSDictionary *visibility = [NSDictionary dictionaryWithContentsOfFile:[guestPath stringByAppendingPathComponent:@"LCPluginVisibility.plist"]];
        NSMutableSet<NSString *> *paths = [NSMutableSet new];
        NSString *resolvedRoot = [guestPath.stringByResolvingSymlinksInPath stringByAppendingString:@"/"];
        // Confirmed external plugins join LC imports without changing their loading or ownership.
        for (id images in @[manifest[@"images"] ?: @[], visibility[@"images"] ?: @[]]) {
            if (![images isKindOfClass:NSArray.class]) continue;
            for (NSString *relative in images) {
                if (![relative isKindOfClass:NSString.class] || relative.isAbsolutePath) continue;
                NSString *path = [guestPath stringByAppendingPathComponent:relative].stringByStandardizingPath;
                NSString *resolved = path.stringByResolvingSymlinksInPath;
                if ([path hasPrefix:[guestPath stringByAppendingString:@"/"]] && [resolved hasPrefix:resolvedRoot] &&
                    ![resolved isEqualToString:NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath]) {
                    [paths addObject:@(imagePathWithoutPrivatePrefix(path.fileSystemRepresentation))];
                    [paths addObject:@(imagePathWithoutPrivatePrefix(resolved.fileSystemRepresentation))];
                }
            }
        }
        hiddenPluginPaths = paths.copy;
        Dl_info rebinderInfo = {};
        dladdr(litehook_rebind_symbol, &rebinderInfo);
        rebinderImage = rebinderInfo.dli_fbase;
    }
    filterLoadedImages = hideLiveContainer;
    hostMainHeader = orig_dyld_get_image_header(lcImageIndex);
    // Registration reports existing images too; future notifications precede their initializers.
    pthread_mutex_lock(&imageRecordsLock);
    deferVisibleRebuild = true;
    pthread_mutex_unlock(&imageRecordsLock);
    _dyld_register_func_for_add_image(guestImageAdded);
    pthread_mutex_lock(&imageRecordsLock);
    deferVisibleRebuild = false;
    rebuildVisibleImages();
    pthread_mutex_unlock(&imageRecordsLock);
    _dyld_register_func_for_remove_image(guestImageRemoved);
    if (hideLiveContainer) {
        LCGlobalRebindAdd((void *)_dyld_image_count, (void *)hook_dyld_image_count, shouldFilterImageAPIs);
        LCGlobalRebindAdd((void *)_dyld_get_image_header, (void *)hook_dyld_get_image_header, shouldFilterImageAPIs);
        LCGlobalRebindAdd((void *)_dyld_get_image_vmaddr_slide, (void *)hook_dyld_get_image_vmaddr_slide, shouldFilterImageAPIs);
        LCGlobalRebindAdd((void *)_dyld_get_image_name, (void *)hook_dyld_get_image_name, shouldFilterImageAPIs);
    }
    
    appExecutableFileTypeOverwritten = !hideLiveContainer;
    
    if(spoofSDKVersion) {
        guestAppSdkVersion = spoofSDKVersion;
        if(!initGuestSDKVersionInfo() ||
           !performHookDyldApi("dyld_program_sdk_at_least", 1, (void**)&orig_dyld_program_sdk_at_least, hook_dyld_program_sdk_at_least) ||
           !performHookDyldApi("dyld_get_program_sdk_version", 0, (void**)&orig_dyld_get_program_sdk_version, hook_dyld_get_program_sdk_version)) {
            return;
        }
    }
    
    hookedDlopen = hookDlopen;
    if(hookDlopen) {
        LCGlobalRebindAdd((void *)dlopen, (void *)jitless_hook_dlopen, NULL);
    }
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    DyldHookLoadableIntoProcess();
#endif
}

void* getGuestAppHeader(void) {
    return (void*)guestMainHeader;
}

uint32_t LCActualDyldImageCount(void) {
    return orig_dyld_image_count();
}

#pragma mark - Fix black screen
#if !TARGET_OS_SIMULATOR
#define HOOK_LOCK_1ST_ARG void *ptr,
#else
#define HOOK_LOCK_1ST_ARG
#endif
static void *lockPtrToIgnore;
static mach_port_t tidToIgnore;
void hook_libdyld_os_unfair_recursive_lock_lock_with_options(HOOK_LOCK_1ST_ARG void* lock, uint32_t options) {
    if(!lockPtrToIgnore) lockPtrToIgnore = lock;
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        os_unfair_recursive_lock_lock_with_options(lock, options);
    }
}
void hook_libdyld_os_unfair_recursive_lock_unlock(HOOK_LOCK_1ST_ARG void* lock) {
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        os_unfair_recursive_lock_unlock(lock);
    }
}

bool hook_libdyld_os_unfair_recursive_lock_trylock(HOOK_LOCK_1ST_ARG void* lock) {
    if(!lockPtrToIgnore) lockPtrToIgnore = lock;
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        return os_unfair_recursive_lock_trylock(lock);
    }
    return true;
}

static void* findDyldSymbolWithCache(NSString* symbolName, void** ptrStorage) {
    if(*ptrStorage) {
        return *ptrStorage;
    }
    void *dyldBase = getDyldBase();
    *ptrStorage = getCachedSymbol(symbolName, dyldBase);
    if(!*ptrStorage) {
        void *dyldBase = getDyldBase();
        uint64_t offset = LCFindSymbolOffset("/usr/lib/dyld", symbolName.UTF8String);
        *ptrStorage = dyldBase + offset;
        saveCachedSymbol(symbolName, dyldBase, offset);
    }
    return *ptrStorage;
}

// return index of that function in vtable
int searchVtable(void** vtable, void *func) {
    for(int i = 0; i < 100; ++i) {
        if(vtable[i] == func) {
            return i;
        }
    }
    return -1;
}

void *dlopen_nolock(const char *path, int mode) {
    tidToIgnore = mach_thread_self();
    const char *libdyldPath = "/usr/lib/system/libdyld.dylib";
    mach_header_u *libdyldHeader = LCGetLoadedImageHeader(0, libdyldPath);
    assert(libdyldHeader != NULL);
#if !TARGET_OS_SIMULATOR
    NSString *lockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_lock_with_options";
    NSString *unlockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_unlock_with_options";
    NSString *tryLockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_trylock";
    void **lockPtr = getCachedSymbol(lockPtrName, libdyldHeader);
    void **unlockPtr = getCachedSymbol(unlockPtrName, libdyldHeader);
    void **trylockPtr = 0;
    bool shouldPatchTrylock = false;
    if(@available(iOS 26.5, *)) {
        shouldPatchTrylock = true;
        trylockPtr = getCachedSymbol(tryLockPtrName, libdyldHeader);
    }
    
    if(!unlockPtr || !lockPtr || (shouldPatchTrylock && !trylockPtr)) {
        void **vtableLibSystemHelpers = litehook_find_dsc_symbol(libdyldPath, "__ZTVN5dyld416LibSystemHelpersE");
        
        if(!lockPtr) {
            void *lockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers42os_unfair_recursive_lock_lock_with_optionsEP26os_unfair_recursive_lock_s24os_unfair_lock_options_t");
            int lockOffset = searchVtable(vtableLibSystemHelpers, lockFunc);
            NSCAssert(lockOffset != -1, @"dyld has changed: lockOffset not found in vtable");
            lockPtr = vtableLibSystemHelpers + lockOffset;
            saveCachedSymbol(lockPtrName, libdyldHeader, (uintptr_t)lockPtr - (uintptr_t)libdyldHeader);
        }
        
        if(!unlockPtr) {
            void *unlockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers31os_unfair_recursive_lock_unlockEP26os_unfair_recursive_lock_s");
            int unlockOffset = searchVtable(vtableLibSystemHelpers, unlockFunc);
            NSCAssert(unlockOffset != -1, @"dyld has changed: unlockOffset not found in vtable");
            unlockPtr = vtableLibSystemHelpers + unlockOffset;
            saveCachedSymbol(unlockPtrName, libdyldHeader, (uintptr_t)unlockPtr - (uintptr_t)libdyldHeader);
        }
        
        if(shouldPatchTrylock && !trylockPtr) {
            // after 26.5b2 dyld4::RuntimeLocks::couldDlopenLock is added and called when dlopen is called with RTLD_NO_LOAD,
            // which calls os_unfair_recursive_lock_trylock, so we should also hook that
            void *tryLockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers32os_unfair_recursive_lock_trylockEP26os_unfair_recursive_lock_s");
            int trylockOffset = searchVtable(vtableLibSystemHelpers, tryLockFunc);
            // in case people use b1, we don't use NSCAssert here
            if(trylockOffset != -1) {
                trylockPtr = vtableLibSystemHelpers + trylockOffset;
                saveCachedSymbol(tryLockPtrName, libdyldHeader, (uintptr_t)trylockPtr - (uintptr_t)libdyldHeader);
            } else {
                NSLog(@"dyld has changed: trylockOffset not found in vtable");
                shouldPatchTrylock = false;
            }
        }
    }
    
    kern_return_t ret;
    mach_vm_address_t vtablePageStart = (mach_vm_address_t)((uint64_t)lockPtr & ~(16384 - 1));
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    void *origLockPtr = *lockPtr, *origUnlockPtr = *unlockPtr, *origTryLockPtr = 0;
    *lockPtr = hook_libdyld_os_unfair_recursive_lock_lock_with_options;
    *unlockPtr = hook_libdyld_os_unfair_recursive_lock_unlock;
    if(shouldPatchTrylock) {
        origTryLockPtr = *trylockPtr;
        *trylockPtr = hook_libdyld_os_unfair_recursive_lock_trylock;
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    
    void *result;
    if(hookedDlopen) {
        result = jitless_hook_dlopen(path, mode);
    } else {
        result = dlopen(path, mode);
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *lockPtr = origLockPtr;
    *unlockPtr = origUnlockPtr;
    if(shouldPatchTrylock) {
        *trylockPtr = origTryLockPtr;
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
#else
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_lock_with_options, hook_libdyld_os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_unlock, hook_libdyld_os_unfair_recursive_lock_unlock, nil);
    void *result = dlopen(path, mode);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_lock_with_options, os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_unlock, os_unfair_recursive_lock_unlock, nil);
#endif
    return result;
}

#pragma mark - Workaround `file system sandbox blocked mmap()`
// when using multitask app in private container, we need to temporarily hook dyld's mmap
void *exception_handler(void *unused) {
    mach_msg_server(mach_exc_server, sizeof(union __RequestUnion__catch_mach_exc_subsystem), excPort, MACH_MSG_OPTION_NONE);
    abort();
}

void *jitless_hook_dlopen(const char *path, int mode) {
    searchDyldFunctions();
    if (!excPort) {
        ensureBreakpointExceptionHandler();
    }
    
    // save old thread states
    exception_mask_t mask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t masksCnt = 1;
    exception_handler_t handler = excPort;
    exception_behavior_t behavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t flavor = ARM_THREAD_STATE64;
    arm_debug_state64_t origDebugState;
    mach_port_t thread = mach_thread_self();
    thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);
    assert(masksCnt == 1);
    
    // hook dyld's mmap
    arm_debug_state64_t hookDebugState = origDebugState;
    hookDebugState.__bvr[0] = (uint64_t)orig_dyld_mmap;
    hookDebugState.__bcr[0] = 0x1e5;
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);
    
    // fixup @loader_path since we cannot use musttail here
    void *result;
    void *callerAddr = __builtin_return_address(0);
    struct dl_info info;
    if (path && !strncmp(path, "@loader_path/", 13) && dladdr(callerAddr, &info)) {
        char resolvedPath[PATH_MAX];
        snprintf(resolvedPath, sizeof(resolvedPath), "%s/%s", dirname((char *)info.dli_fname), path + 13);
        result = orig_dlopen(resolvedPath, mode);
    } else {
        result = orig_dlopen(path, mode);
    }
    
    // restore old thread states
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, ARM_DEBUG_STATE64_COUNT);
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);
    
    return result;
}

void* jitless_hook_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset) {
    void *map = __mmap(addr, len, prot, flags, fd, offset);
    // only handle mapping __TEXT segment from fd outside of permitted path
    if (map != MAP_FAILED || !(prot & PROT_EXEC) || fd < 0) return map;
    
    // to get around `file system sandbox blocked mmap()` we temporarily move it to permitted path
    char filePath[PATH_MAX];
    if (fcntl(fd, F_GETPATH, filePath) != 0) return map;
    char newTmpPath[PATH_MAX];
    sprintf(newTmpPath, "%s/Documents/.fd%d.dylib", getenv("LP_HOME_PATH"), fd);
    rename(filePath, newTmpPath);
    map = __mmap(addr, len, prot, flags, fd, offset);
    rename(newTmpPath, filePath);
    
    return map;
}

static void *machOChainedFixupsValidLinkedit;
static void *machOHeaderValidLinkeditStructure;
static void *machoErrorCtor;

void bypass_linkedit_checks(void (^block)(void)) {
    void *validLinkedit = findDyldSymbolWithCache(@"__ZNK6mach_o13ChainedFixups13validLinkeditEybNSt3__14spanIKNS_13MappedSegmentELm18446744073709551615EEEb", &machOChainedFixupsValidLinkedit);
    void *validLinkeditStructure = findDyldSymbolWithCache(@"__ZNK6mach_o6Header22validStructureLinkeditERKNS_6PolicyEy", &machOHeaderValidLinkeditStructure);
    arm_debug_state64_t origValidLinkeditDebugState = {0};
    exception_mask_t validLinkeditMask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t validLinkeditMasksCnt = 1;
    exception_handler_t validLinkeditHandler = excPort;
    exception_behavior_t validLinkeditBehavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t validLinkeditFlavor = ARM_THREAD_STATE64;
    mach_port_t thread = mach_thread_self();
    if(validLinkedit) {
        ensureBreakpointExceptionHandler();
        validLinkeditHandler = excPort;
        thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
        assert(validLinkeditMasksCnt == 1);

        arm_debug_state64_t hookDebugState = origValidLinkeditDebugState;
        hookDebugState.__bvr[1] = (uint64_t)validLinkedit;
        hookDebugState.__bcr[1] = 0x1e5;
        hookDebugState.__bvr[2] = (uint64_t)validLinkeditStructure;
        hookDebugState.__bcr[2] = 0x1e5;
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);
    }

    block();
    
    if(validLinkedit) {
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, ARM_DEBUG_STATE64_COUNT);
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
    }
}

void bypass_os_variant_has_internal_content(void (^block)(void)) {
#if !TARGET_OS_SIMULATOR
    const char *libsystem_darwinPath = "/usr/lib/system/libsystem_darwin.dylib";
    mach_header_u *libsystem_darwinHeader = LCGetLoadedImageHeader(0, libsystem_darwinPath);
    NSString *internalRelTypeName = @"_internal_release_type";
    uint32_t *internalRelTypePtr = getCachedSymbol(internalRelTypeName, libsystem_darwinHeader);
    if (!internalRelTypePtr) {
        internalRelTypePtr = litehook_find_dsc_symbol(libsystem_darwinPath, internalRelTypeName.UTF8String);
        uint64_t offset = (uint64_t)((void*)internalRelTypePtr - (void*)libsystem_darwinHeader);
        saveCachedSymbol(internalRelTypeName, libsystem_darwinHeader, offset);
    }
    
    uint32_t orig = *internalRelTypePtr;
    *internalRelTypePtr = 3;
#endif
    
    // Bypass iOS 16's +[SpringBoardUI load] crash
    Class xctest = objc_allocateClassPair(NSObject.class, "XCTestConfiguration", 0);
    if (xctest) objc_registerClassPair(xctest);
    
    block();
    
    if (xctest) objc_disposeClassPair(xctest);
#if !TARGET_OS_SIMULATOR
    *internalRelTypePtr = orig;
#endif
}

kern_return_t catch_mach_exception_raise_state( mach_port_t exception_port, exception_type_t exception, const mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, const thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    arm_thread_state64_t *old = (arm_thread_state64_t *)old_state;
    arm_thread_state64_t *new = (arm_thread_state64_t *)new_state;
    uint64_t pc = arm_thread_state64_get_pc(*old);
    // TODO: merge with dyld bypass?
    if(pc == (uint64_t)orig_dyld_mmap) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        arm_thread_state64_set_pc_fptr(*new, jitless_hook_mmap);
        return KERN_SUCCESS;
    } else if (pc == (uint64_t)machOChainedFixupsValidLinkedit || pc == (uint64_t)machOHeaderValidLinkeditStructure) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        static char emptyValidLinkeditBuffer[100] = "Create an issue on LiveContainer GitHub if you see this.";
        void (*ctor)(void* self, char* msg) = (void (*)(void*, char*))findDyldSymbolWithCache(@"__ZN6mach_o5ErrorC1EPKcz", &machoErrorCtor);
        ctor((void *)old->__x[8], emptyValidLinkeditBuffer);
        // not sure if this offset will change again
        *(uint8_t *)(((void *)old->__x[8]) + 0xa0) = 0;
        arm_thread_state64_set_pc_presigned_fptr(*new, arm_thread_state64_get_lr_fptr(*old) ?: (void *)arm_thread_state64_get_lr(*old));
        return KERN_SUCCESS;
    }
    NSLog(@"[DyldLVBypass] Unknown breakpoint at pc: %p", (void*)pc);
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt) {
    abort();
}

kern_return_t catch_mach_exception_raise_state_identity(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    abort();
}
