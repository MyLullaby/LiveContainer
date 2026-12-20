@import Darwin;
@import Foundation;
@import MachO;
#import "../litehook/src/litehook.h"
#import "LCUtils.h"
#include "dyld_cache_format.h"

static uint32_t rnd32(uint32_t v, uint32_t r) {
    r--;
    return (v + r) & ~r;
}

struct dyld_all_image_infos *_alt_dyld_get_all_image_infos(void) {
    static struct dyld_all_image_infos *result;
    if (result) {
        return result;
    }
    struct task_dyld_info dyld_info;
    mach_vm_address_t image_infos;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    kern_return_t ret;
    ret = task_info(mach_task_self_,
                    TASK_DYLD_INFO,
                    (task_info_t)&dyld_info,
                    &count);
    if (ret != KERN_SUCCESS) {
        return NULL;
    }
    image_infos = dyld_info.all_image_info_addr;
    result = (struct dyld_all_image_infos *)image_infos;
    return result;
}

static uint32_t get_chained_fixups_seg_count(void *macho, struct linkedit_data_command *fixups) {
    printf("[*] Found DYLD_CHAINED_FIXUPS!\n");
    
    if (fixups->dataoff == 0 || fixups->datasize < sizeof(struct dyld_chained_fixups_header)) {
        printf("\t\t[!] Invalid chained fixups payload\n");
        return 0;
    }
    
    off_t fixups_offset = fixups->dataoff;
    struct dyld_chained_fixups_header *header = (struct dyld_chained_fixups_header *)(macho+fixups_offset);
    
    if (header->starts_offset == 0 || header->starts_offset + sizeof(struct dyld_chained_starts_in_image) > fixups->datasize) {
        printf("\t\t[!] No chained starts to patch\n");

        return 0;
    }
    
    off_t starts_offset = fixups_offset + header->starts_offset;
    uint32_t *seg_count = (uint32_t *)(macho+starts_offset);

    return *seg_count;
}


static void insertDylibCommand(uint32_t cmd, const char *path, struct mach_header_64 *header) {
    const char *name = cmd==LC_ID_DYLIB ? basename((char *)path) : path;
    struct dylib_command *dylib;
    size_t cmdsize = sizeof(struct dylib_command) + rnd32((uint32_t)strlen(name) + 1, 8);
    if (cmd == LC_ID_DYLIB) {
        // Make this the first load command on the list (like dylibify does), or some UE3 games may break
        dylib = (struct dylib_command *)(sizeof(struct mach_header_64) + (uintptr_t)header);
        memmove((void *)((uintptr_t)dylib + cmdsize), (void *)dylib, header->sizeofcmds);
        bzero(dylib, cmdsize);
    } else {
        dylib = (struct dylib_command *)(sizeof(struct mach_header_64) + (void *)header+header->sizeofcmds);
    }
    dylib->cmd = cmd;
    dylib->cmdsize = cmdsize;
    dylib->dylib.name.offset = sizeof(struct dylib_command);
    dylib->dylib.compatibility_version = 0x10000;
    dylib->dylib.current_version = 0x10000;
    dylib->dylib.timestamp = 2;
    strncpy((void *)dylib + dylib->dylib.name.offset, name, strlen(name));
    header->ncmds++;
    header->sizeofcmds += dylib->cmdsize;
}

static void replaceDylinkerWithIDDylibCommand(struct dylinker_command* dylinkerCommand, const char *path) {
    uint32_t size = dylinkerCommand->cmdsize;
    struct dylib_command* newDylibCommand = (struct dylib_command*)dylinkerCommand;
    newDylibCommand->cmd = LC_ID_DYLIB;

    newDylibCommand->dylib.name.offset = sizeof(struct dylib_command);
    newDylibCommand->dylib.compatibility_version = 0x10000;
    newDylibCommand->dylib.current_version = 0x10000;
    newDylibCommand->dylib.timestamp = 2;
    uint32_t nameSize = size - sizeof(struct dylib_command);
    // we only have 8 bytes to use
    const char* name = basename((char *)path);
    strncpy((void *)newDylibCommand + newDylibCommand->dylib.name.offset, name, nameSize);
    *((char *)newDylibCommand + newDylibCommand->dylib.name.offset + nameSize - 1) = 0;
}

static void insertRPathCommand(const char *path, struct mach_header_64 *header) {
    struct rpath_command *rpath = (struct rpath_command *)(sizeof(struct mach_header_64) + (void *)header+header->sizeofcmds);
    rpath->cmd = LC_RPATH;
    rpath->cmdsize = sizeof(struct rpath_command) + rnd32((uint32_t)strlen(path) + 1, 8);
    rpath->path.offset = sizeof(struct rpath_command);
    strncpy((void *)rpath + rpath->path.offset, path, strlen(path));
    header->ncmds++;
    header->sizeofcmds += rpath->cmdsize;
}

void LCPatchAddRPath(const char *path, struct mach_header_64 *header) {
    insertRPathCommand("@executable_path/../../Tweaks", header);
    insertRPathCommand("@loader_path", header);
}

void LCPatchCommonSectionAlignment(struct mach_header_64 *header, bool enabled, NSMutableDictionary<NSString *, NSNumber *> *originalAlignments) {
    if (!enabled && originalAlignments.count == 0) {
        return;
    }

    uint32_t sectionIndex = 0;
    struct load_command *command = (void *)header + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (command->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *segment = (void *)command;
            struct section_64 *sections = (void *)command + sizeof(struct segment_command_64);
            for (uint32_t j = 0; j < segment->nsects; j++, sectionIndex++) {
                struct section_64 *section = &sections[j];
                if (strncmp(segment->segname, "__DATA", sizeof(segment->segname)) != 0 ||
                    strncmp(section->sectname, "__common", sizeof(section->sectname)) != 0 ||
                    (section->flags & SECTION_TYPE) != S_ZEROFILL) {
                    continue;
                }

                // Section ordinals survive LC_ID_DYLIB insertion; include the slice to keep FAT images independent.
                NSString *key = [NSString stringWithFormat:@"%u:%u:%u", header->cputype, header->cpusubtype, sectionIndex];
                if (enabled) {
                    // Only relax the verified 32 KB zero-fill case, without moving data or changing code sections.
                    if (section->align == 15 && (section->addr & 0x3fff) == 0) {
                        originalAlignments[key] = @(section->align);
                        section->align = 14;
                    }
                } else if (originalAlignments[key]) {
                    if (section->align == 14) {
                        section->align = originalAlignments[key].unsignedIntValue;
                    }
                    [originalAlignments removeObjectForKey:key];
                }
            }
        }
        command = (void *)command + command->cmdsize;
    }
}

int LCPatchExecSlice(const char *path, struct mach_header_64 *header, uint64_t sliceSize, bool doInject, bool reserveTweakLoaderSlot) {
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    int ans = 0;
    // Literally convert an executable to a dylib
    if (header->magic == MH_MAGIC_64) {
        //assert(header->flags & MH_PIE);
        header->filetype = MH_DYLIB;
        header->flags |= MH_NO_REEXPORTED_DYLIBS;
        header->flags &= ~MH_PIE;
    }

    // Patch __PAGEZERO to map just a single zero page, fixing "out of address space"
    struct segment_command_64 *seg = (struct segment_command_64 *)imageHeaderPtr;
    assert(seg->cmd == LC_SEGMENT_64 || seg->cmd == LC_ID_DYLIB);
    if (seg->cmd == LC_SEGMENT_64 && seg->vmaddr == 0) {
        seg->vmaddr = 0x100000000 - 0x4000;
        seg->vmsize = 0x4000;
    }

    BOOL hasDylibCommand = NO;
    struct dylib_command * dylibLoaderCommand = 0;
    const char *tweakLoaderPath = "@loader_path/../../Tweaks/TweakLoader.dylib";
    const char *libCppPath = "/usr/lib/libc++.1.dylib";
    int textSectionOffest = 0;
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    struct dylinker_command* dylinkerCommand = 0;
    bool codeSignatureCommandFound = false;
    uint32_t loadCommandSegCount = 0;
    for(int i = 0; i < header->ncmds; i++) {
        if(command->cmd == LC_ID_DYLIB) {
            hasDylibCommand = YES;
        } else if(command->cmd == LC_LOAD_DYLIB) {
            struct dylib_command *dylib = (struct dylib_command *)command;
            char *dylibName = (void *)dylib + dylib->dylib.name.offset;
            if (!strncmp(dylibName, tweakLoaderPath, strlen(tweakLoaderPath))) {
                dylibLoaderCommand = dylib;
            }
        } else if(command->cmd == 0x114514) {
            dylibLoaderCommand = (struct dylib_command *)command;
        } else if(command->cmd == LC_SEGMENT_64) {
            struct segment_command_64* seglc = (struct segment_command_64*)command;
            loadCommandSegCount++;
            if (strcmp("__TEXT", seglc->segname) == 0) {
                for (uint32_t j = 0; j < seglc->nsects; j++) {
                    struct section_64* sect = (struct section_64*)(((void*)command + sizeof(struct segment_command_64) + sizeof(struct section_64) * j));
                    if (0 == strcmp("__text", sect->sectname)) {
                        textSectionOffest = sect->offset;
                    }
                }
            }
        } else if (command->cmd == LC_CODE_SIGNATURE) {
            codeSignatureCommandFound = true;
        } else if (command->cmd == LC_LOAD_DYLINKER) {
            dylinkerCommand = (struct dylinker_command*)command;
        } else if (command->cmd == LC_DYLD_CHAINED_FIXUPS) {
            if(loadCommandSegCount != get_chained_fixups_seg_count((void*)header, (struct linkedit_data_command *)command)) {
                ans |= PATCH_EXEC_RESULT_SEG_COUNT_MISMATCH;
            }
        } else if (command->cmd == LC_SYMTAB) {
            struct symtab_command* symtabCmd = (struct symtab_command* )command;
            if (symtabCmd->stroff & 7) {
                ans |= PATCH_EXEC_RESULT_MISALIGNED_LINKEDIT_STRING_POOL;
            }
        }
        
        command = (struct load_command *)((void *)command + command->cmdsize);
    }
    long freeLoadCommandCountLeft = (void*)header + textSectionOffest - (void*)command;
    int tweakLoaderLoadDylibCmdSize = 0x48;
    
    // Insert command priority: LC_CODE_SIGNATURE > LC_ID_DYLIB > LC_LOAD_DYLIB
    if(!codeSignatureCommandFound) {
        freeLoadCommandCountLeft -= 0x10;
    }
    
    int idDylibCommandSize = sizeof(struct dylib_command) + rnd32((uint32_t)strlen(basename((char*)path)) + 1, 8);
    if(!hasDylibCommand) {
        if (freeLoadCommandCountLeft >= idDylibCommandSize) {
            freeLoadCommandCountLeft -= idDylibCommandSize;
            insertDylibCommand(LC_ID_DYLIB, path, header);
        } else if (dylinkerCommand) {
            // #1042 fix: if there's not enough space for LC_ID_DYLIB we resue LC_LOAD_DYLINKER's space for LC_ID_DYLIB
            replaceDylinkerWithIDDylibCommand(dylinkerCommand, path);
        }
    }

    if (dylibLoaderCommand) {
        dylibLoaderCommand->cmd = doInject ? LC_LOAD_DYLIB : 0x114514;
        strcpy((void *)dylibLoaderCommand + dylibLoaderCommand->dylib.name.offset, doInject ? tweakLoaderPath : libCppPath);
    } else if (doInject || reserveTweakLoaderSlot) {
        if (freeLoadCommandCountLeft >= tweakLoaderLoadDylibCmdSize) {
            freeLoadCommandCountLeft -= tweakLoaderLoadDylibCmdSize;
            insertDylibCommand(doInject ? LC_LOAD_DYLIB : 0x114514, doInject ? tweakLoaderPath : libCppPath, header);
        } else {
            // Not enough free space of injection tweak loader!
            ans |= PATCH_EXEC_RESULT_NO_SPACE_FOR_TWEAKLOADER;
        }
    }
    
    // Ensure No duplicated dylibs, often caused by incorrect tweak injection
    // https://github.com/LiveContainer/LiveContainer/issues/582
    // https://github.com/apple-oss-distributions/dyld/blob/93bd81f9d7fcf004fcebcb66ec78983882b41e71/mach_o/Header.cpp#L678
    struct load_command *command2 = (struct load_command *)imageHeaderPtr;
    __block int   depCount = 0;
    const char**  depPaths = malloc(header->ncmds * sizeof(char*));
    for(int i = 0; i < header->ncmds; i++) {
        switch ( command2->cmd ) {
            case LC_LOAD_DYLIB:
            case LC_LOAD_WEAK_DYLIB:
            case LC_REEXPORT_DYLIB:
            case LC_LOAD_UPWARD_DYLIB: {
                char* loadPath =  (void *)command2 + ((struct dylib_command*)command2)->dylib.name.offset;
                for ( int i = 0; i < depCount; ++i ) {
                    if ( strcmp(loadPath, depPaths[i]) == 0 ) {
                        // replace this duplicated dylib command with an invalid command number
                        command2->cmd = 0x114515;
                        continue;
                    }
                }
                depPaths[depCount] = loadPath;
                ++depCount;
            }
        }
        command2 = (struct load_command *)((void *)command2 + command2->cmdsize);
    }
    free(depPaths);
    
    return ans;
}

void LCUnpatchExecSlice(struct mach_header_64 *header) {
    if (!header || header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64) {
        return;
    }

    uint8_t *cmdsStart = (uint8_t *)header + sizeof(struct mach_header_64);
    uint32_t oldSizeOfCmds = header->sizeofcmds;
    uint32_t oldNCmds = header->ncmds;

    // Restore Mach-O header filetype and flags (MH_DYLIB -> MH_EXECUTE, restore MH_PIE)
    if (header->filetype == MH_DYLIB) {
        header->filetype = MH_EXECUTE;
        header->flags &= ~MH_NO_REEXPORTED_DYLIBS;
        header->flags |= MH_PIE;
    }

    // First pass: check whether LC_LOAD_DYLINKER is still present and restore __PAGEZERO
    bool hasLoadDylinker = false;
    uint8_t *cursor = cmdsStart;
    uint8_t *cmdsEnd = cmdsStart + oldSizeOfCmds;
    for (uint32_t i = 0; i < oldNCmds; i++) {
        if (cursor + sizeof(struct load_command) > cmdsEnd) break;
        struct load_command *lc = (struct load_command *)cursor;
        if (lc->cmdsize < sizeof(struct load_command) || cursor + lc->cmdsize > cmdsEnd) break;

        if (lc->cmd == LC_LOAD_DYLINKER) {
            hasLoadDylinker = true;
        } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__PAGEZERO", sizeof(seg->segname)) == 0 &&
                seg->vmaddr == (0x100000000ULL - 0x4000ULL) &&
                seg->vmsize == 0x4000ULL) {
                seg->vmaddr = 0;
                seg->vmsize = 0x100000000ULL;
            }
        }
        cursor += lc->cmdsize;
    }

    // Second pass: compact load commands in-place, removing LC-injected commands
    // and restoring LC_LOAD_DYLINKER if it was overwritten in-place by LC_ID_DYLIB
    const char *tweakLoaderPath = "@loader_path/../../Tweaks/TweakLoader.dylib";
    size_t tweakLoaderPathLen = strlen(tweakLoaderPath);
    const char *dyldPath = "/usr/lib/dyld";
    size_t dyldMinCmdSize = sizeof(struct dylinker_command) + strlen(dyldPath) + 1;

    uint8_t *readPtr = cmdsStart;
    uint8_t *writePtr = cmdsStart;
    uint32_t newNCmds = 0;
    bool restoredDylinker = false;

    for (uint32_t i = 0; i < oldNCmds; i++) {
        if (readPtr + sizeof(struct load_command) > cmdsEnd) break;
        struct load_command *lc = (struct load_command *)readPtr;
        uint32_t cmdsize = lc->cmdsize;
        if (cmdsize < sizeof(struct load_command) || readPtr + cmdsize > cmdsEnd) break;

        bool removeCmd = false;
        bool convertToDylinker = false;

        if (lc->cmd == LC_ID_DYLIB) {
            if (!hasLoadDylinker && !restoredDylinker && cmdsize >= dyldMinCmdSize) {
                convertToDylinker = true;
                restoredDylinker = true;
            } else {
                removeCmd = true;
            }
        } else if (lc->cmd == 0x114514 || lc->cmd == 0x114515) {
            removeCmd = true;
        } else if (lc->cmd == LC_LOAD_DYLIB && cmdsize >= sizeof(struct dylib_command)) {
            struct dylib_command *dylib = (struct dylib_command *)lc;
            uint32_t nameOffset = dylib->dylib.name.offset;
            if (nameOffset < cmdsize) {
                const char *dylibName = (const char *)lc + nameOffset;
                size_t maxLen = cmdsize - nameOffset;
                if (maxLen >= tweakLoaderPathLen && strncmp(dylibName, tweakLoaderPath, tweakLoaderPathLen) == 0) {
                    removeCmd = true;
                }
            }
        }

        if (!removeCmd) {
            if (writePtr != readPtr) {
                memmove(writePtr, readPtr, cmdsize);
            }
            if (convertToDylinker) {
                struct dylinker_command *dylinker = (struct dylinker_command *)writePtr;
                bzero(dylinker, cmdsize);
                dylinker->cmd = LC_LOAD_DYLINKER;
                dylinker->cmdsize = cmdsize;
                dylinker->name.offset = sizeof(struct dylinker_command);
                strncpy((char *)dylinker + dylinker->name.offset, dyldPath, cmdsize - dylinker->name.offset - 1);
            }
            writePtr += cmdsize;
            newNCmds++;
        }

        readPtr += cmdsize;
    }

    uint32_t newSizeOfCmds = (uint32_t)(writePtr - cmdsStart);
    if (newSizeOfCmds < oldSizeOfCmds) {
        bzero(writePtr, oldSizeOfCmds - newSizeOfCmds);
    }
    header->ncmds = newNCmds;
    header->sizeofcmds = newSizeOfCmds;
}

NSString *LCParseMachO(const char *path, bool readOnly, LCParseMachOCallback callback) {
    int fd = open(path, readOnly ? O_RDONLY : O_RDWR, (mode_t)readOnly ? 0400 : 0600);
    if (fd < 0) {
        return [NSString stringWithFormat:@"Failed to open %s: %s", path, strerror(errno)];
    }
    struct stat s;
    if (fstat(fd, &s) != 0 || s.st_size < (off_t)sizeof(uint32_t)) {
        int err = errno;
        close(fd);
        return [NSString stringWithFormat:@"Failed to stat %s: %s", path, strerror(err)];
    }
    void *map = mmap(NULL, s.st_size, readOnly ? PROT_READ : (PROT_READ | PROT_WRITE), readOnly ? MAP_PRIVATE : MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        int err = errno;
        close(fd);
        return [NSString stringWithFormat:@"Failed to map %s: %s", path, strerror(err)];
    }

    uint32_t magic = *(uint32_t *)map;
    if (magic == FAT_CIGAM) {
        // Find compatible slice
        struct fat_header *header = (struct fat_header *)map;
        struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header));
        for (int i = 0; i < OSSwapInt32(header->nfat_arch); i++) {
            int cputype = OSSwapInt32(arch->cputype);
            if (cputype == CPU_TYPE_ARM64 || cputype == CPU_TYPE_ARM) {
                uint32_t offset = OSSwapInt32(arch->offset);
                uint32_t size = OSSwapInt32(arch->size);
                if ((uint64_t)offset <= (uint64_t)s.st_size && (uint64_t)size <= (uint64_t)s.st_size - offset) {
                    callback(path, (struct mach_header_64 *)(map + offset), fd, map, size);
                }
            }
            arch = (struct fat_arch *)((void *)arch + sizeof(struct fat_arch));
        }
    } else if (magic == MH_MAGIC_64 || magic == MH_MAGIC) {
        callback(path, (struct mach_header_64 *)map, fd, map, s.st_size);
    } else {
        munmap(map, s.st_size);
        close(fd);
        return @"Not a Mach-O file";
    }

    if (!readOnly) {
        msync(map, s.st_size, MS_SYNC);
    }
    munmap(map, s.st_size);
    close(fd);
    return nil;
}

NSString *LCPatchMachOFixupARM64eSlice(const char *path) {
    int fd = open(path, O_RDWR, 0600);
    if(fd < 0) {
        return [NSString stringWithFormat:@"Failed to open %s: %s", path, strerror(errno)];
    }
    struct stat s = {0};
    fstat(fd, &s);
    void *map = mmap(NULL, s.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if(map == MAP_FAILED) {
        close(fd);
        return [NSString stringWithFormat:@"Failed to map %s: %s", path, strerror(errno)];
    }

    uint32_t magic = *(uint32_t *)map;
    if(magic == FAT_CIGAM) {
        // Find arm64e slice without CPU_SUBTYPE_LIB64
        struct fat_header *header = (struct fat_header *)map;
        struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header));
        for(int i = 0; i < OSSwapInt32(header->nfat_arch); i++) {
            if(OSSwapInt32(arch->cputype) == CPU_TYPE_ARM64 && OSSwapInt32(arch->cpusubtype) == CPU_SUBTYPE_ARM64E) {
                struct mach_header_64 *header = (struct mach_header_64 *)(map + OSSwapInt32(arch->offset));
                header->cpusubtype |= CPU_SUBTYPE_LIB64;
                arch->cpusubtype = htonl(header->cpusubtype);
                break;
            }
            arch = (struct fat_arch *)((void *)arch + sizeof(struct fat_arch));
        }
    }

    msync(map, s.st_size, MS_SYNC);
    munmap(map, s.st_size);
    close(fd);
    return nil;
}

void LCPatchAppBundleFixupARM64eSlice(NSURL *bundleURL) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:bundleURL includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    for (NSURL *fileURL in enumerator) {
        if ([fileURL.pathExtension isEqualToString:@"dylib"]) {
            LCPatchMachOFixupARM64eSlice(fileURL.path.fileSystemRepresentation);
        } else if ([fileURL.pathExtension isEqualToString:@"framework"]) {
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[fileURL URLByAppendingPathComponent:@"Info.plist"]];
            NSString *executableName = info[@"CFBundleExecutable"];
            if(!executableName) {
                executableName = fileURL.lastPathComponent.stringByDeletingPathExtension;
            }
            NSURL *executableURL = [fileURL URLByAppendingPathComponent:executableName];
            LCPatchMachOFixupARM64eSlice(executableURL.path.fileSystemRepresentation);
        }
    }
}

void LCChangeMachOUUID(struct mach_header_64 *header) {
    struct load_command *command = (struct load_command *)(header + 1);
    for(int i = 0; i < header->ncmds; i++) {
        if(command->cmd == LC_UUID) {
            struct uuid_command *uuidCmd = (struct uuid_command *)command;
            // let's add the first byte by 1
            uuidCmd->uuid[0] += 1;
            break;
        }
        command = (struct load_command *)((void *)command + command->cmdsize);
    }
}

const uint8_t* LCGetMachOUUID(struct mach_header_64 *header) {
    if (!header) return NULL;
    if(*(uint32_t*)header != 0x646c7964) { // dyld
        // Find load commands
        const struct load_command* command = (const struct load_command*)(header + 1);
        
        // Iterate through load commands to find LC_SYMTAB
        for(uint32_t i = 0; i < header->ncmds; i++) {
            if(command->cmd == LC_UUID) {
                return ((const struct uuid_command*)command)->uuid;
            }
            command = (const struct load_command*)((void *)command + command->cmdsize);
        }
        return NULL;
    } else {
        struct dyld_cache_header* dsc_header = (struct dyld_cache_header*)header;
        return dsc_header->uuid;
    }
}

bool LCIsMachOEncrypted(struct mach_header_64 *header) {
    size_t size = header->cputype==CPU_TYPE_ARM64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    struct load_command *command = (struct load_command *)((uint64_t)header + size);
    for(int i = 0; i < header->ncmds; i++) {
        if(command->cmd == LC_ENCRYPTION_INFO || command->cmd == LC_ENCRYPTION_INFO_64) {
            return ((struct encryption_info_command *)command)->cryptid != 0;
        }
        command = (struct load_command *)((void *)command + command->cmdsize);
    }
    return NO;
}

uint64_t LCFindSymbolOffset(const char *basePath, const char *symbol) {
#if !TARGET_OS_SIMULATOR
    const char *path = basePath;
#else
    char path[PATH_MAX];
    const char *rootPath = getenv("DYLD_ROOT_PATH") ?: "";
    snprintf(path, sizeof(path), "%s%s", rootPath, basePath);
#endif
    __block uint64_t offset = 0;
    LCParseMachO(path, true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
        if(header->cputype != CPU_TYPE_ARM64) return;
        void *result = litehook_find_symbol_file(header, symbol);
        if(result) {
            offset = (uint64_t)result - (uint64_t)header;
        }
    });
    NSCAssert(offset != 0, @"Failed to find symbol %s in %s", symbol, path);
    return offset;
}

mach_header_u *LCGetLoadedImageHeader(int i0, const char* name) {
    for(uint32_t i = i0; i < _dyld_image_count(); ++i) {
        const char* imgName = _dyld_get_image_name(i);
        // cover simulator path aswell
        if(imgName && strcmp(imgName + (strlen(imgName) - strlen(name)), name) == 0) {
            return (struct mach_header_64*)_dyld_get_image_header(i);
        }
    }
    return NULL;
}

#if TARGET_OS_SIMULATOR
// Make it init first on simulator to find dyld_sim
__attribute__((constructor))
#endif
void *getDyldBase(void) {
    static void *dyldBase = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dyldBase = (void *)_alt_dyld_get_all_image_infos()->dyldImageLoadAddress;
    });
#if !TARGET_OS_SIMULATOR
    return dyldBase;
#else
    static void *dyldSimBase = NULL;
    if(!dyldSimBase) {
        __block size_t textSize = 0;
        LCParseMachO("/usr/lib/dyld", true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
            if(header->cputype != CPU_TYPE_ARM64) return;
            getsegmentdata(header, SEG_TEXT, &textSize);
        });
        NSArray *callStack = [NSThread callStackReturnAddresses];
        for(NSNumber *addr in callStack.reverseObjectEnumerator) {
            // the first addresss outside of dyld's text is dyld_sim
            uintptr_t addrValue = addr.unsignedLongLongValue;
            if(addrValue < (uintptr_t)dyldBase || addrValue >= (uintptr_t)dyldBase + textSize) {
                dyldSimBase = (void *)(addrValue & ~PAGE_MASK);
                while (((mach_header_u *)dyldSimBase)->magic != MH_MAGIC_64) {
                    dyldSimBase -= PAGE_SIZE;
                }
                break;
            }
        }
    }
    return dyldSimBase;
#endif
}

struct code_signature_command {
    uint32_t    cmd;
    uint32_t    cmdsize;
    uint32_t    dataoff;
    uint32_t    datasize;
};

// from zsign
struct ui_CS_BlobIndex {
    uint32_t type;                    /* type of entry */
    uint32_t offset;                /* offset of entry */
};

struct ui_CS_SuperBlob {
    uint32_t magic;                    /* magic number */
    uint32_t length;                /* total length of SuperBlob */
    uint32_t count;                    /* number of index entries following */
    //CS_BlobIndex index[];            /* (count) entries */
    /* followed by Blobs in no particular order as indicated by offsets in index */
};

struct ui_CS_blob {
    uint32_t magic;
    uint32_t length;
};

static uint32_t lcReadBigEndianUInt32(const uint8_t *ptr) {
    uint32_t val = 0;
    memcpy(&val, ptr, sizeof(val));
    return OSSwapBigToHostInt32(val);
}

NSDictionary<NSString *, id> *LCExtractMachOCodeSignatureInfo(const char *path) {
    if (!path || path[0] == '\0') {
        return nil;
    }

    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        return nil;
    }

    struct stat s = {0};
    if (fstat(fd, &s) != 0 || s.st_size < (off_t)sizeof(uint32_t)) {
        close(fd);
        return nil;
    }

    size_t fileSize = (size_t)s.st_size;
    void *map = mmap(NULL, fileSize, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return nil;
    }

    const uint8_t *base = (const uint8_t *)map;
    const uint8_t *slice = NULL;
    size_t sliceSize = 0;

    uint32_t topMagic = *(const uint32_t *)base;
    if (topMagic == FAT_CIGAM && fileSize >= sizeof(struct fat_header)) {
        const struct fat_header *fh = (const struct fat_header *)base;
        uint32_t nfat = OSSwapInt32(fh->nfat_arch);
        if (nfat <= (fileSize - sizeof(struct fat_header)) / sizeof(struct fat_arch)) {
            const struct fat_arch *archs = (const struct fat_arch *)(base + sizeof(struct fat_header));
            for (uint32_t i = 0; i < nfat; i++) {
                if ((int32_t)OSSwapInt32(archs[i].cputype) == CPU_TYPE_ARM64) {
                    uint64_t off = OSSwapInt32(archs[i].offset);
                    uint64_t sz = OSSwapInt32(archs[i].size);
                    if (off <= fileSize && sz <= fileSize - off && sz >= sizeof(struct mach_header_64)) {
                        slice = base + off;
                        sliceSize = (size_t)sz;
                    }
                    break;
                }
            }
        }
    } else if (topMagic == FAT_CIGAM_64 && fileSize >= sizeof(struct fat_header)) {
        const struct fat_header *fh = (const struct fat_header *)base;
        uint32_t nfat = OSSwapInt32(fh->nfat_arch);
        if (nfat <= (fileSize - sizeof(struct fat_header)) / sizeof(struct fat_arch_64)) {
            const struct fat_arch_64 *archs = (const struct fat_arch_64 *)(base + sizeof(struct fat_header));
            for (uint32_t i = 0; i < nfat; i++) {
                if ((int32_t)OSSwapInt32(archs[i].cputype) == CPU_TYPE_ARM64) {
                    uint64_t off = OSSwapInt64(archs[i].offset);
                    uint64_t sz = OSSwapInt64(archs[i].size);
                    if (off <= fileSize && sz <= fileSize - off && sz >= sizeof(struct mach_header_64)) {
                        slice = base + off;
                        sliceSize = (size_t)sz;
                    }
                    break;
                }
            }
        }
    } else if (topMagic == MH_MAGIC_64 && fileSize >= sizeof(struct mach_header_64)) {
        const struct mach_header_64 *mh = (const struct mach_header_64 *)base;
        if (mh->cputype == CPU_TYPE_ARM64) {
            slice = base;
            sliceSize = fileSize;
        }
    }

    NSMutableDictionary<NSString *, id> *result = nil;
    if (slice && sliceSize >= sizeof(struct mach_header_64)) {
        const struct mach_header_64 *mh = (const struct mach_header_64 *)slice;
        if (mh->magic == MH_MAGIC_64 && mh->cputype == CPU_TYPE_ARM64 &&
            mh->sizeofcmds <= sliceSize - sizeof(struct mach_header_64)) {
            const uint8_t *cmdsStart = slice + sizeof(struct mach_header_64);
            const uint8_t *cmdsEnd = cmdsStart + mh->sizeofcmds;
            const uint8_t *cursor = cmdsStart;
            uint32_t csOff = 0;
            uint32_t csSize = 0;
            bool foundCS = false;

            for (uint32_t i = 0; i < mh->ncmds; i++) {
                if ((size_t)(cmdsEnd - cursor) < sizeof(struct load_command)) {
                    break;
                }
                const struct load_command *lc = (const struct load_command *)cursor;
                if (lc->cmdsize < sizeof(struct load_command) || (size_t)(cmdsEnd - cursor) < lc->cmdsize) {
                    break;
                }
                if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof(struct linkedit_data_command)) {
                    const struct linkedit_data_command *csCmd = (const struct linkedit_data_command *)lc;
                    csOff = csCmd->dataoff;
                    csSize = csCmd->datasize;
                    foundCS = true;
                    break;
                }
                cursor += lc->cmdsize;
            }

            if (foundCS && csSize >= sizeof(struct ui_CS_SuperBlob) &&
                (uint64_t)csOff <= sliceSize && (uint64_t)csSize <= sliceSize - csOff) {
                const uint8_t *csBase = slice + csOff;
                uint32_t superMagic = lcReadBigEndianUInt32(csBase);
                uint32_t superLen = lcReadBigEndianUInt32(csBase + 4);
                uint32_t count = lcReadBigEndianUInt32(csBase + 8);
                if (superMagic == 0xfade0cc0 &&
                    superLen >= sizeof(struct ui_CS_SuperBlob) &&
                    superLen <= csSize &&
                    count <= (superLen - sizeof(struct ui_CS_SuperBlob)) / sizeof(struct ui_CS_BlobIndex)) {
                    result = [NSMutableDictionary dictionary];
                    const uint8_t *indexBase = csBase + sizeof(struct ui_CS_SuperBlob);

                    for (uint32_t i = 0; i < count; i++) {
                        uint32_t slotType = lcReadBigEndianUInt32(indexBase + i * sizeof(struct ui_CS_BlobIndex));
                        uint32_t slotOffset = lcReadBigEndianUInt32(indexBase + i * sizeof(struct ui_CS_BlobIndex) + 4);
                        if (slotOffset > superLen || superLen - slotOffset < sizeof(struct ui_CS_blob)) {
                            continue;
                        }

                        const uint8_t *subBase = csBase + slotOffset;
                        uint32_t subMagic = lcReadBigEndianUInt32(subBase);
                        uint32_t subLen = lcReadBigEndianUInt32(subBase + 4);
                        if (subLen < sizeof(struct ui_CS_blob) || subLen > superLen - slotOffset) {
                            continue;
                        }

                        if (slotType == 0 && subMagic == 0xfade0c02 && subLen >= 24) {
                            uint32_t version = lcReadBigEndianUInt32(subBase + 8);
                            uint32_t identOffset = lcReadBigEndianUInt32(subBase + 20);
                            if (identOffset >= 24 && identOffset < subLen) {
                                size_t maxIdentLen = subLen - identOffset;
                                const char *identPtr = (const char *)(subBase + identOffset);
                                size_t identLen = strnlen(identPtr, maxIdentLen);
                                if (identLen > 0 && identLen < maxIdentLen) {
                                    NSString *ident = [[NSString alloc] initWithBytes:identPtr length:identLen encoding:NSUTF8StringEncoding];
                                    if (ident.length > 0) {
                                        result[@"signingIdentifier"] = ident;
                                    }
                                }
                            }
                            if (version >= 0x20200 && subLen >= 52) {
                                uint32_t teamOffset = lcReadBigEndianUInt32(subBase + 48);
                                if (teamOffset >= 52 && teamOffset < subLen) {
                                    size_t maxTeamLen = subLen - teamOffset;
                                    const char *teamPtr = (const char *)(subBase + teamOffset);
                                    size_t teamLen = strnlen(teamPtr, maxTeamLen);
                                    if (teamLen > 0 && teamLen < maxTeamLen) {
                                        NSString *teamID = [[NSString alloc] initWithBytes:teamPtr length:teamLen encoding:NSUTF8StringEncoding];
                                        if (teamID.length > 0) {
                                            result[@"teamID"] = teamID;
                                        }
                                    }
                                }
                            }
                        } else if (slotType == 5 && subMagic == 0xfade7171 && subLen > sizeof(struct ui_CS_blob)) {
                            NSData *xmlData = [NSData dataWithBytes:subBase + sizeof(struct ui_CS_blob)
                                                             length:subLen - sizeof(struct ui_CS_blob)];
                            id parsed = xmlData ? [NSPropertyListSerialization propertyListWithData:xmlData options:0 format:nil error:nil] : nil;
                            if ([parsed isKindOfClass:NSDictionary.class] && [(NSDictionary *)parsed count] > 0) {
                                result[@"entitlements"] = parsed;
                            }
                        }
                    }
                }
            }
        }
    }

    munmap(map, fileSize);
    close(fd);
    return result.count > 0 ? [result copy] : nil;
}


struct code_signature_command* findSignatureCommand(struct mach_header_64* header) {
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    struct code_signature_command* codeSignCommand = 0;
    for(int i = 0; i < header->ncmds; i++) {
        if(command->cmd == LC_CODE_SIGNATURE) {
            codeSignCommand = (struct code_signature_command*)command;
            break;
        }
        command = (struct load_command *)((void *)command + command->cmdsize);
    }
    return codeSignCommand;
}

NSString* getEntitlementXML(struct mach_header_64* header, void** entitlementXMLPtrOut) {
    struct code_signature_command* codeSignCommand = findSignatureCommand(header);

    if(!codeSignCommand) {
        return @"Unable to find LC_CODE_SIGNATURE command.";
    }
    struct ui_CS_SuperBlob* blob = (void*)header + codeSignCommand->dataoff;
    if(blob->magic != OSSwapInt32(0xfade0cc0)) {
        return [NSString stringWithFormat:@"CodeSign blob magic mismatch %8x.", blob->magic];
    }
    struct ui_CS_BlobIndex* entitlementBlobIndex = 0;
    struct ui_CS_BlobIndex* nowIndex = (void*)blob + sizeof(struct ui_CS_SuperBlob);
    for(int i = 0; i < OSSwapInt32(blob->count); i++) {
        if(OSSwapInt32(nowIndex->type) == 5) {
            entitlementBlobIndex = nowIndex;
            break;
        }
        nowIndex = (void*)nowIndex + sizeof(struct ui_CS_BlobIndex);
    }
    if(entitlementBlobIndex == 0) {
        return @"[LC] entitlement blob index not found.";
    }
    struct ui_CS_blob* entitlementBlob = (void*)blob + OSSwapInt32(entitlementBlobIndex->offset);
    if(entitlementBlob->magic != OSSwapInt32(0xfade7171)) {
        return [NSString stringWithFormat:@"EntitlementBlob magic mismatch %8x.", blob->magic];
    };
    int32_t xmlLength = OSSwapInt32(entitlementBlob->length) - sizeof(struct ui_CS_blob);
    void* xmlPtr = (void*)entitlementBlob + sizeof(struct ui_CS_blob);
    
    if(entitlementXMLPtrOut) {
        *entitlementXMLPtrOut = xmlPtr;
    }

    // entitlement xml in executable don't have \0 so we have to copy it first
    char* xmlString = malloc(xmlLength + 1);
    memcpy(xmlString, xmlPtr, xmlLength);
    xmlString[xmlLength] = 0;

    NSString* ans = [NSString stringWithUTF8String:xmlString];
    free(xmlString);
    return ans;
}

bool checkCodeSignature(const char* path) {
    __block bool checked = false;
    __block bool ans = false;
    LCParseMachO(path, true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
        if(checked || header->cputype != CPU_TYPE_ARM64) {
            return;
        }
        checked = true;
        
        struct code_signature_command* codeSignatureCommand = findSignatureCommand(header);
        if(!codeSignatureCommand) {
            return;
        }
        off_t sliceOffset = (void*)header - filePtr;
        fsignatures_t siginfo;
        siginfo.fs_file_start = sliceOffset;
        siginfo.fs_blob_start = (void*)(long)(codeSignatureCommand->dataoff);
        siginfo.fs_blob_size  = codeSignatureCommand->datasize;
        int addFileSigsReault = fcntl(fd, F_ADDFILESIGS_RETURN, &siginfo);
        if ( addFileSigsReault == -1 ) {
            ans = false;
            return;
        }
        
        fchecklv_t checkInfo;
        char     messageBuffer[512];
        messageBuffer[0]                = '\0';
        checkInfo.lv_error_message_size = sizeof(messageBuffer);
        checkInfo.lv_error_message      = messageBuffer;
        checkInfo.lv_file_start= sliceOffset;
        int checkLVresult = fcntl(fd, F_CHECK_LV, &checkInfo);
        
        if (checkLVresult == 0) {
            ans = true;
            return;
        } else {
            ans = false;
            return;
        }
    });
    return ans;
}

NSString* getExecutableEntitlementXML(NSString* path) {
    __block NSString* ans = @"Failed to find main executable?";
    // it seems the debug build messes the code signature region up, so we search the executable file on the disk instead.
    LCParseMachO(path.UTF8String, true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
        ans = getEntitlementXML(header, 0);
    });
    return ans;
}
