#import "SideloadAppGroups.h"
#import "../Shared/GSPhotosCompatibility.h"
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdlib.h>

// Sideloaded IPAs lack Google's shared App Group entitlements:
// 1. GIPAppGroups + CCTLogWriter repeatedly query containermanagerd and log
//    missing-group warnings with symbolicated backtraces on every Clearcut write.
// 2. ARIFileUtility.init returns nil without a group container, leaving
//    ARIUploader._fileUtility nil; messaging [nil fileDescriptorForUploader]
//    returns 0, wrapping guarded Skywalk fd 0 in NSFileHandle and crashing the
//    process with EXC_GUARD (GUARD_TYPE_FD) on close(0).
static NSURL *(*GSOriginalAppGroupContainer)(id, SEL, NSString *);
static void *(*GSOriginalARIUploaderInit)(void *, SEL, id, id, id);
static void (*GSOriginalARIUploadNext)(id, SEL);
static void (*GSOriginalARIUploadInterval)(id, SEL, NSInteger);
static Ivar GSARIFileUtilityIvar;
static NSLock *GSAppGroupLock;
static NSMutableDictionary<NSString *, NSURL *> *GSAppGroupCache;
static NSURL *GSAppGroupsOverrideRoot;
static Class GSAppGroupsOverrideManagerClass;
static atomic_bool GSAppGroupFallbackUsed, GSARIGuardTriggered;

static BOOL GSValidAppGroupIdentifier(id value) {
    if (![value isKindOfClass:NSString.class])
        return NO;
    NSString *identifier = value;
    if (!identifier.length || identifier.length > 240 || [identifier isEqualToString:@"."] ||
        [identifier isEqualToString:@".."] || [identifier containsString:@".."] ||
        [identifier containsString:@"/"] || [identifier containsString:@"\\"])
        return NO;
    return [identifier rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location ==
           NSNotFound;
}

static NSURL *GSAppGroupsRootURL(void) {
    if (GSAppGroupsOverrideRoot)
        return GSAppGroupsOverrideRoot;
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask]
                         .firstObject;
    return [support URLByAppendingPathComponent:@"GoToHP-AppGroups" isDirectory:YES];
}

static NSURL *GSAppGroupContainerURL(id manager, SEL selector, NSString *groupIdentifier) {
    if (!GSValidAppGroupIdentifier(groupIdentifier)) {
        if ([groupIdentifier isKindOfClass:NSString.class])
            return GSOriginalAppGroupContainer(manager, selector, groupIdentifier);
        return nil;
    }
    [GSAppGroupLock lock];
    NSURL *cached = GSAppGroupCache[groupIdentifier];
    [GSAppGroupLock unlock];
    if (cached && [NSFileManager.defaultManager fileExistsAtPath:cached.path])
        return cached;

    NSURL *native = GSOriginalAppGroupContainer(manager, selector, groupIdentifier);
    if (native)
        return native;

    NSURL *root = GSAppGroupsRootURL();
    if (!root)
        return nil;
    [GSAppGroupLock lock];
    NSURL *result = GSAppGroupCache[groupIdentifier];
    if (!result || ![NSFileManager.defaultManager fileExistsAtPath:result.path]) {
        NSFileManager *fm = NSFileManager.defaultManager;
        if ([fm createDirectoryAtURL:root
                withIntermediateDirectories:YES
                                 attributes:@{
                                     NSFilePosixPermissions : @0700
                                 }
                                      error:nil]) {
            [root setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
            NSURL *candidate = [root URLByAppendingPathComponent:groupIdentifier isDirectory:YES];
            if ([fm createDirectoryAtURL:candidate
                    withIntermediateDirectories:YES
                                     attributes:@{
                                         NSFilePosixPermissions : @0700
                                     }
                                          error:nil]) {
                GSAppGroupCache[groupIdentifier] = candidate;
                result = candidate;
                atomic_store(&GSAppGroupFallbackUsed, YES);
            }
        }
    }
    [GSAppGroupLock unlock];
    return result;
}

static void *GSARIUploaderInit(void *object, SEL selector, id service, id fileUtility, id queue) {
    if (!fileUtility) {
        atomic_store(&GSARIGuardTriggered, YES);
        id consumed = (__bridge_transfer id)object;
        (void)consumed;
        return NULL;
    }
    return GSOriginalARIUploaderInit(object, selector, service, fileUtility, queue);
}

static BOOL GSARIHasFileUtility(id uploader) {
    if (!uploader || !GSARIFileUtilityIvar)
        return YES;
    if (object_getIvar(uploader, GSARIFileUtilityIvar) != nil)
        return YES;
    atomic_store(&GSARIGuardTriggered, YES);
    return NO;
}

static void GSARIUploadNext(id uploader, SEL selector) {
    if (!GSARIHasFileUtility(uploader))
        return;
    GSOriginalARIUploadNext(uploader, selector);
}

static void GSARIUploadInterval(id uploader, SEL selector, NSInteger seconds) {
    if (!GSARIHasFileUtility(uploader))
        return;
    GSOriginalARIUploadInterval(uploader, selector, seconds);
}

void GSInstallSideloadAppGroups(void) {
    const char *liveContainer = getenv("LC_HOME_PATH");
    if ((liveContainer && *liveContainer) || !GSPhotosHostSupported())
        return;
    @synchronized(NSFileManager.class) {
        Class managerClass = GSAppGroupsOverrideManagerClass ?: NSFileManager.class;
        SEL selector = @selector(containerURLForSecurityApplicationGroupIdentifier:);
        if (!GSOriginalAppGroupContainer &&
            GSPhotosHasMethod(managerClass,
                              @"containerURLForSecurityApplicationGroupIdentifier:", "@@:@")) {
            GSAppGroupLock = [NSLock new];
            GSAppGroupCache = [NSMutableDictionary dictionary];
            Method method = class_getInstanceMethod(managerClass, selector);
            GSOriginalAppGroupContainer = (void *)method_getImplementation(method);
            class_replaceMethod(managerClass, selector, (IMP)GSAppGroupContainerURL,
                                method_getTypeEncoding(method));
        }
        Class uploader = GSPhotosResolveClass(@"ARIUploader", @"ARIUploader");
        if (uploader && !GSOriginalARIUploaderInit &&
            GSPhotosHasMethod(uploader, @"initWithService:fileUtility:queue:", "@@:@@@")) {
            SEL initSel = NSSelectorFromString(@"initWithService:fileUtility:queue:");
            Method method = class_getInstanceMethod(uploader, initSel);
            GSOriginalARIUploaderInit = (void *)method_getImplementation(method);
            class_replaceMethod(uploader, initSel, (IMP)GSARIUploaderInit,
                                method_getTypeEncoding(method));
        }
        // Fallback guard if a future update changes ARIUploader's initializer parameters:
        // inspect _fileUtility before upload methods can wrap fd 0.
        if (uploader && !GSARIFileUtilityIvar) {
            Ivar ivar = class_getInstanceVariable(uploader, "_fileUtility");
            const char *enc = ivar ? ivar_getTypeEncoding(ivar) : NULL;
            if (enc && enc[0] == '@') {
                GSARIFileUtilityIvar = ivar;
                if (!GSOriginalARIUploadNext && GSPhotosHasMethod(uploader, @"uploadNext", "v@:")) {
                    SEL nextSel = NSSelectorFromString(@"uploadNext");
                    Method method = class_getInstanceMethod(uploader, nextSel);
                    GSOriginalARIUploadNext = (void *)method_getImplementation(method);
                    class_replaceMethod(uploader, nextSel, (IMP)GSARIUploadNext,
                                        method_getTypeEncoding(method));
                }
                if (!GSOriginalARIUploadInterval &&
                    GSPhotosHasMethod(uploader, @"uploadWithMinimumIntervalSeconds:", "v@:q")) {
                    SEL intervalSel = NSSelectorFromString(@"uploadWithMinimumIntervalSeconds:");
                    Method method = class_getInstanceMethod(uploader, intervalSel);
                    GSOriginalARIUploadInterval = (void *)method_getImplementation(method);
                    class_replaceMethod(uploader, intervalSel, (IMP)GSARIUploadInterval,
                                        method_getTypeEncoding(method));
                }
            }
        }
    }
}

NSDictionary *GSSideloadAppGroupsSnapshot(void) {
    NSUInteger count = 0;
    if (GSAppGroupLock) {
        [GSAppGroupLock lock];
        count = GSAppGroupCache.count;
        [GSAppGroupLock unlock];
    }
    BOOL ariGuarded = GSOriginalARIUploaderInit != NULL || GSOriginalARIUploadNext != NULL ||
                      GSOriginalARIUploadInterval != NULL;
    return @{
        @"containerHook" : @(GSOriginalAppGroupContainer != NULL),
        @"ariUploaderGuard" : @(ariGuarded),
        @"fallbackUsed" : @(atomic_load(&GSAppGroupFallbackUsed)),
        @"ariGuardTriggered" : @(atomic_load(&GSARIGuardTriggered)),
        @"fallbackGroupCount" : @(count)
    };
}
