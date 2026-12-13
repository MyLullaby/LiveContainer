#ifndef Dyld_h
#define Dyld_h

#include <mach-o/dyld.h>
#include <stdint.h>

void* hook_dlsym(void *handle, const char *symbol);
uint32_t hook_dyld_image_count(void);
const struct mach_header* hook_dyld_get_image_header(uint32_t image_index);
intptr_t hook_dyld_get_image_vmaddr_slide(uint32_t image_index);
const char* hook_dyld_get_image_name(uint32_t image_index);

extern void* (*orig_dlsym)(void *handle, const char *symbol);
extern uint32_t (*orig_dyld_image_count)(void);
extern const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index);
extern intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t image_index);
extern const char* (*orig_dyld_get_image_name)(uint32_t image_index);

#endif
