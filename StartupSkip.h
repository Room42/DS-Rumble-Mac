// Included by SaveGuard.m. Version-specific data hook, not an executable patch.
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <stdatomic.h>
#import "RuntimeFingerprints.h"

static _Atomic(bool) startupSkipEligible;
static uintptr_t startupSkipVtable;
static void (*splashUpdateOriginal)(void *, float);
static void (*splashFinishOriginal)(void *);
static BOOL startupSkipApplied;
static BOOL startupSkipRequested = YES;

static BOOL startupSkipHasCheckpoint(NSArray *games) {
    for (GKSavedGame *game in games) {
        if ([game.name hasSuffix:@".checkpoint.dat"]) return YES;
    }
    return NO;
}

static void startupSkipValidated(NSArray *games) {
    BOOL eligible = startupSkipRequested && startupSkipHasCheckpoint(games);
    atomic_store_explicit(&startupSkipEligible, eligible, memory_order_release);
    logState(eligible ? @"STARTUP_SKIP enabled: existing checkpoint payload validated"
                      : @"STARTUP_SKIP disabled: no checkpoint save");
}

static void splashUpdate(void *object, float delta) {
    if (!startupSkipApplied &&
        atomic_load_explicit(&startupSkipEligible, memory_order_acquire) &&
        object && *(uintptr_t *)object == startupSkipVtable) {
        startupSkipApplied = YES;
        logState(@"STARTUP_SKIP finishing splash on its first active engine update");
        // OnPageOn is too early: the splash must be in the manager's active
        // stack before its native finish callback posts MenuActionQuitMenu.
        splashFinishOriginal(object);
        return;
    }
    splashUpdateOriginal(object, delta);
}

static void startupSkipInstall(void) {
#ifndef DS_GUARD_TESTING
    if (!startupSkipRequested) { logState(@"STARTUP_SKIP disabled in settings"); return; }
    intptr_t slide = 0;
    BOOL found = NO;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (_dyld_get_image_header(i)->filetype == MH_EXECUTE) {
            slide = _dyld_get_image_vmaddr_slide(i);
            found = YES;
            break;
        }
    }
    if (!found) return;

    // DSUISplashScreenMenuDataSource's Update slot in __DATA_CONST.
    void **slot = (void **)(0x105729a58 + slide);
    void *expected = (void *)(0x1036fa560 + slide);
    void *actual = NULL;
    if (!DSReadMemory((uintptr_t)slot, &actual, sizeof(actual)) || actual != expected ||
        !DSMatchesMemory(DSSplashUpdateAddress + slide, DSSplashUpdateBytes, sizeof(DSSplashUpdateBytes)) ||
        !DSMatchesMemory(DSSplashFinishAddress + slide, DSSplashFinishBytes, sizeof(DSSplashFinishBytes))) {
        logState(@"STARTUP_SKIP unavailable: code/vtable fingerprints differ; game launch allowed");
        return;
    }
    uintptr_t page = (uintptr_t)slot & ~((uintptr_t)vm_page_size - 1);
    if (mach_vm_protect(mach_task_self(), page, vm_page_size, FALSE,
                        VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        logState(@"STARTUP_SKIP unavailable: data page protected");
        return;
    }
    startupSkipVtable = 0x1057299e0 + slide;
    splashUpdateOriginal = (void (*)(void *, float))expected;
    splashFinishOriginal = (void (*)(void *))(0x1036f9f60 + slide);
    *slot = (void *)splashUpdate;
    mach_vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ);
    logState(@"STARTUP_SKIP update hook installed; dormant until checkpoint validation");
#endif
}
