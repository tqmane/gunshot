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
static NSLock *GSAppGroupLock;
static NSMutableDictionary<NSString *, NSURL *> *GSAppGroupCache;
static NSURL *GSAppGroupsOverrideRoot;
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

static id GSARIUploaderInit(NS_CONSUMED id object, SEL selector, id service, id fileUtility,
                            id queue) NS_RETURNS_RETAINED {
    if (!fileUtility) {
        atomic_store(&GSARIGuardTriggered, YES);
        return nil;
    }
    void *raw = (__bridge_retained void *)object;
    return (__bridge_transfer id)GSOriginalARIUploaderInit(raw, selector, service, fileUtility,
                                                           queue);
}

void GSInstallSideloadAppGroups(void) {
    const char *liveContainer = getenv("LC_HOME_PATH");
    if ((liveContainer && *liveContainer) || !GSPhotosHostSupported())
        return;
    @synchronized(NSFileManager.class) {
        SEL selector = @selector(containerURLForSecurityApplicationGroupIdentifier:);
        if (!GSOriginalAppGroupContainer &&
            GSPhotosHasMethod(
                NSFileManager.class,
                @"containerURLForSecurityApplicationGroupIdentifier:", "@24@0:8@16")) {
            GSAppGroupLock = [NSLock new];
            GSAppGroupCache = [NSMutableDictionary dictionary];
            Method method = class_getInstanceMethod(NSFileManager.class, selector);
            GSOriginalAppGroupContainer = (void *)method_getImplementation(method);
            class_replaceMethod(NSFileManager.class, selector, (IMP)GSAppGroupContainerURL,
                                "@24@0:8@16");
        }
        Class uploader = NSClassFromString(@"ARIUploader");
        if (!GSOriginalARIUploaderInit &&
            GSPhotosHasMethod(uploader,
                              @"initWithService:fileUtility:queue:", "@40@0:8@16@24@32")) {
            SEL initSel = NSSelectorFromString(@"initWithService:fileUtility:queue:");
            GSOriginalARIUploaderInit =
                (void *)method_getImplementation(class_getInstanceMethod(uploader, initSel));
            class_replaceMethod(uploader, initSel, (IMP)GSARIUploaderInit, "@40@0:8@16@24@32");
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
    return @{
        @"containerHook" : @(GSOriginalAppGroupContainer != NULL),
        @"ariUploaderGuard" : @(GSOriginalARIUploaderInit != NULL),
        @"fallbackUsed" : @(atomic_load(&GSAppGroupFallbackUsed)),
        @"ariGuardTriggered" : @(atomic_load(&GSARIGuardTriggered)),
        @"fallbackGroupCount" : @(count)
    };
}
