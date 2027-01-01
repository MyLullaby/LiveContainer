#ifndef LC_GLOBAL_REBIND_H
#define LC_GLOBAL_REBIND_H

#include <stdbool.h>
#include <stdint.h>
#include <mach-o/loader.h>
#import "../../litehook/src/litehook.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef bool (*LCGlobalRebindFilter)(const mach_header_u *header, const char *imagePath);

void LCGlobalRebindBeginBatch(void);
void LCGlobalRebindCommitBatch(void);
bool LCGlobalRebindAdd(void *replacee, void *replacement, LCGlobalRebindFilter exceptionFilter);
void *LCGlobalRebindLookupDlsym(void *symbol, const void *callerAddress);
const char *LCGlobalRebindFindImageNameWithHint(const struct mach_header *header, uint32_t *outIndex, uint32_t *tlsHint);

#ifdef __cplusplus
}
#endif

#endif
