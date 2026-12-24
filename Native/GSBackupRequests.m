#import "../Shared/GSPhotosRuntime.h"
#import "../Shared/GSLocalization.h"
#import "GSBackupRequests.h"
#import "GSNativeRouting.h"
#import "GSNativeAccount.h"
#import "../Media/GSExporter.h"
#import "GSUploadMonitor.h"
#import "../Shared/IPCProtocol.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// Manual/automatic backup: Go commits, then native lookup confirms the remote
// item. Block native payload fallback; report success only after lookup.
@interface GSBackupTransfer : NSObject
@property (atomic) BOOL cancelled;
@property (atomic) BOOL cancelGo;
@property (atomic) BOOL reconciling;
@property (atomic) BOOL finished;
@property (atomic) double progress;
@property (atomic, copy) NSString *jobID;
@property (nonatomic, copy) NSString *account;
// SSO userID string; native request credentials.accountID is a separate object.
@property (nonatomic, copy) NSString *identityIdentifier;
@property (nonatomic, copy) NSString *localID;
@end
@implementation GSBackupTransfer
@end
static char GSTransferKey;
static BOOL GSInstalled;
static NSObject *GSLock;
static NSMutableDictionary *GSCounts;
// Each overlapping request owns one registration, even for the same asset.
static NSCountedSet *GSReconciling;
static dispatch_queue_t GSPrepareQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("dev.tqmane.gunshot.backup-prepare", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(queue, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    });
    return queue;
}
static dispatch_queue_t GSPollQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("dev.tqmane.gunshot.backup-poll", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(queue, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    });
    return queue;
}
static void GSCount(NSString *key) {
    @synchronized(GSLock) {
        GSCounts[key] = @([GSCounts[key] unsignedIntegerValue] + 1);
    }
}
BOOL GSBackupRequestsAvailable(void) {
    return GSInstalled;
}
NSDictionary *GSBackupRequestsSnapshot(void) {
    if (!GSInstalled)
        return @{@"available" : @NO};
    @synchronized(GSLock) {
        NSMutableDictionary *d = [GSCounts mutableCopy];
        d[@"available"] = @YES;
        d[@"enabled"] = GSNativeRoutingEnabled() ? @YES : @NO;
        return d;
    }
}
static void GSFail(id request, NSInteger code) {
    NSError *error = [NSError
        errorWithDomain:@"GoToHP.Backup"
                   code:code
               userInfo:@{
                   NSLocalizedDescriptionKey : GSL(
                       @"Check the GoToHP queue for details. Native upload has not been used.")
               }];
    if (GSPhotosCompletionForClass(object_getClass(request)) == GSPhotosCompletionCode)
        // The legacy native API constructs an NSError from a numeric failure code.
        ((void (*)(id, SEL, BOOL, id, NSInteger))objc_msgSend)(
            request, NSSelectorFromString(GSPhotosAssetCompletion(object_getClass(request))), NO,
            nil, code);
    else if (GSPhotosObjectHasMethod(request,
                                     @"didCompleteWithSuccess:resultantMediaItem:error:", "v@:B@@"))
        ((void (*)(id, SEL, BOOL, id, id))objc_msgSend)(
            request, NSSelectorFromString(@"didCompleteWithSuccess:resultantMediaItem:error:"), NO,
            nil, error);
    else if (GSPhotosObjectHasMethod(request, @"handleError:", "v@:@"))
        ((void (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"handleError:"),
                                              error);
    else if (GSPhotosObjectHasMethod(request, @"handleErrorWithCode:", "v@:q"))
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            request, NSSelectorFromString(@"handleErrorWithCode:"), code);
    else if (GSPhotosObjectHasMethod(request, @"didCompleteWithError:resultantMediaItem:", "v@:@@"))
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            request, NSSelectorFromString(@"didCompleteWithError:resultantMediaItem:"), error, nil);
}
static BOOL GSCanPrepare(NSDictionary *options) {
#if GS_JAILED
    NSDictionary *runtime = GSEmbeddedRuntimeSnapshot();
    return options && [runtime[@"conditionsAccepted"] boolValue] &&
           [runtime[@"foreground"] boolValue] && [runtime[@"networkOnline"] boolValue] &&
           ![options[@"paused"] boolValue] &&
           (![options[@"wifiOnly"] boolValue] || [runtime[@"wifi"] boolValue]) &&
           (![options[@"chargingOnly"] boolValue] || [runtime[@"charging"] boolValue]);
#else
    // The daemon owns upload conditions. PhotoKit export still needs the host;
    // after seal, daemon execution must not depend on host foreground state.
    NSDictionary *conditions = GSRequest(@{@"op" : @"upload_summary"}, nil)[@"conditions"];
    return options && GSUploadHostForeground() && [conditions[@"online"] boolValue] &&
           ![conditions[@"paused"] boolValue] &&
           (![options[@"wifiOnly"] boolValue] || [conditions[@"wifi"] boolValue]) &&
           (![options[@"chargingOnly"] boolValue] || [conditions[@"charging"] boolValue]);
#endif
}
static BOOL GSStillAuthorized(GSBackupTransfer *transfer) {
    return !transfer.cancelled && GSNativeRoutingEnabled() &&
           [GSNativeRoutingAccount() isEqual:transfer.account] &&
           GSNativeIdentityMatches(transfer.identityIdentifier);
}
static void GSReportProgress(id request, GSBackupTransfer *transfer, NSDictionary *state) {
    NSNumber *uploaded = state[@"uploaded"], *total = state[@"total"];
    if (![uploaded isKindOfClass:NSNumber.class] || ![total isKindOfClass:NSNumber.class] ||
        !isfinite(uploaded.doubleValue) || !isfinite(total.doubleValue) || total.doubleValue <= 0)
        return;
    double progress = fmin(1, fmax(0, uploaded.doubleValue / total.doubleValue));
    dispatch_async(dispatch_get_main_queue(), ^{
        if (transfer.cancelled || transfer.finished || transfer.reconciling ||
            transfer.progress == progress)
            return;
        if (!GSNativeIdentityMatches(transfer.identityIdentifier) ||
            !GSNativeAccountMatches(
                GSPhotosGetObject(GSPhotosGetObject(request, @"credentials"), @"accountID")))
            return;
        if (!GSPhotosObjectHasMethod(request, @"progress", "d@:"))
            return;
        transfer.progress = progress;
        id delegate = GSPhotosGetObject(request, @"delegate");
        if (GSPhotosObjectHasMethod(delegate, @"uploadRequestDidProgress:", "v@:@")) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                delegate, NSSelectorFromString(@"uploadRequestDidProgress:"), request);
            GSCount(@"progressUpdates");
        }
    });
}
static void GSCompleteTransfer(id request, SEL selector, IMP original, GSBackupTransfer *transfer,
                               BOOL completed) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (transfer.cancelled)
            return;
        if (!completed) {
            GSCount(@"failed");
            GSFail(request, 3);
            return;
        }
        if (!GSStillAuthorized(transfer) ||
            !GSNativeAccountMatches(
                GSPhotosGetObject(GSPhotosGetObject(request, @"credentials"), @"accountID"))) {
            GSCount(@"authorizationChanged");
            GSFail(request, 2);
            return;
        }
        // Refresh native backup state from the server; GSGuard blocks re-upload.
        @synchronized(GSLock) {
            if (transfer.cancelled || transfer.finished)
                return;
            transfer.reconciling = YES;
            [GSReconciling addObject:transfer.localID];
        }
        GSCount(@"reconciling");
        ((void (*)(id, SEL))original)(request, selector);
    });
}
static void GSPollBackupJob(id request, SEL selector, IMP original, GSBackupTransfer *transfer,
                            NSString *job, NSDate *deadline, BOOL immediate) {
    void (^step)(void) = ^{
        @autoreleasepool {
            if (transfer.cancelled)
                return;
            if (deadline.timeIntervalSinceNow <= 0) {
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            NSError *error = nil;
            NSDictionary *state = GSRequest(@{@"op" : @"job", @"id" : job}, &error);
            if (!state) {
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            GSReportProgress(request, transfer, state);
            NSString *phase = state[@"state"];
            if ([phase isEqual:@"completed"]) {
                GSCompleteTransfer(request, selector, original, transfer,
                                   [state[@"mediaKey"] length] > 0);
                return;
            }
            if ([phase isEqual:@"failed"] || [phase isEqual:@"cancelled"]) {
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            GSPollBackupJob(request, selector, original, transfer, job, deadline, NO);
        }
    };
    if (immediate)
        dispatch_async(GSPollQueue(), step);
    else
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), GSPollQueue(), step);
}
static void GSPrepareTransfer(id request, SEL selector, IMP original, GSBackupTransfer *transfer,
                              PHAsset *asset, NSString *destination, NSDictionary *options) {
    dispatch_async(GSPrepareQueue(), ^{
        @autoreleasepool {
            if (transfer.cancelled)
                return;
            NSError *error = nil;
            __block BOOL authorized = NO;
            dispatch_sync(dispatch_get_main_queue(), ^{
                authorized = GSStillAuthorized(transfer);
            });
            if (!authorized) {
                if (!transfer.cancelled)
                    GSCount(@"authorizationChanged");
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            NSURL *directory =
                [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                           stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                           isDirectory:YES];
            NSArray *files = nil;
            if ([NSFileManager.defaultManager createDirectoryAtURL:directory
                                       withIntermediateDirectories:YES
                                                        attributes:@{
                                                            NSFilePosixPermissions : @0700
                                                        }
                                                             error:&error])
                files = GSExportAsset(asset, directory, &error);
            dispatch_sync(dispatch_get_main_queue(), ^{
                authorized = GSStillAuthorized(transfer);
            });
            if (files && !authorized && !transfer.cancelled)
                GSCount(@"authorizationChanged");
            NSString *job =
                (authorized && files)
                    ? GSImportFiles(files, destination, options[@"quality"] ?: @"original",
                                    asset.creationDate, &error)
                    : nil;
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
            BOOL cancelNow = NO;
            @synchronized(GSLock) {
                transfer.jobID = job;
                cancelNow = job != nil && transfer.cancelled && transfer.cancelGo;
            }
            if (cancelNow)
                GSRequest(@{@"op" : @"cancel", @"id" : job}, nil);
            if (!job) {
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            GSCount(@"queued");
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:24 * 60 * 60];
            GSPollBackupJob(request, selector, original, transfer, job, deadline, YES);
        }
    });
}
static void GSAwaitPrepareConditions(id request, SEL selector, IMP original,
                                     GSBackupTransfer *transfer, PHAsset *asset,
                                     NSString *destination, NSDate *prepareDeadline,
                                     BOOL immediate) {
    // Non-blocking condition wait: never sleep on global QOS_CLASS_UTILITY threads,
    // which otherwise starves PhotoKit's PHAssetResourceManager completion callbacks.
    void (^check)(void) = ^{
        @autoreleasepool {
            if (transfer.cancelled)
                return;
            NSError *error = nil;
            NSDictionary *accounts = GSRequest(@{@"op" : @"accounts"}, &error);
            NSDictionary *options = error ? nil : GSRequest(@{@"op" : @"options"}, &error);
            if (!error && ![accounts[@"selected"] isEqual:destination])
                error = [NSError errorWithDomain:@"GoToHP.Backup" code:2 userInfo:nil];
            if (error) {
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            if (!GSCanPrepare(options)) {
                if (!transfer.cancelled && prepareDeadline.timeIntervalSinceNow > 0) {
                    GSAwaitPrepareConditions(request, selector, original, transfer, asset,
                                             destination, prepareDeadline, NO);
                    return;
                }
                GSCompleteTransfer(request, selector, original, transfer, NO);
                return;
            }
            GSPrepareTransfer(request, selector, original, transfer, asset, destination, options);
        }
    };
    if (immediate)
        dispatch_async(GSPollQueue(), check);
    else
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), GSPollQueue(), check);
}
static void GSStart(id request, SEL selector, IMP original) {
    GSBackupTransfer *existing = objc_getAssociatedObject(request, &GSTransferKey);
    if (existing) {
        if (existing.reconciling)
            ((void (*)(id, SEL))original)(request, selector);
        return;
    }
    if (!GSNativeRoutingEnabled()) {
        ((void (*)(id, SEL))original)(request, selector);
        return;
    }
    PHAsset *asset = GSPhotosGetObject(request, @"asset");
    // Export the PHAsset original, not a compressed GMUUploadAsset.
    if (![asset isKindOfClass:PHAsset.class]) {
        GSCount(@"unsupported");
        GSFail(request, 1);
        return;
    }
    BOOL reconciling;
    @synchronized(GSLock) {
        reconciling = [GSReconciling containsObject:asset.localIdentifier];
    }
    if (reconciling) {
        ((void (*)(id, SEL))original)(request, selector);
        return;
    }
    GSBackupTransfer *transfer = [GSBackupTransfer new];
    transfer.localID = asset.localIdentifier;
    objc_setAssociatedObject(request, &GSTransferKey, transfer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    GSCount(@"intercepted");
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *account = GSNativeAccountSummary();
        NSString *destination = GSNativeRoutingAccount();
        if (transfer.cancelled)
            return;
        if (![destination isEqual:account[@"email"]] ||
            !GSNativeAccountMatches(
                GSPhotosGetObject(GSPhotosGetObject(request, @"credentials"), @"accountID"))) {
            GSCount(@"accountMismatch");
            GSFail(request, 2);
            return;
        }
        transfer.account = destination;
        transfer.identityIdentifier = account[@"identifier"];
        NSDate *prepareDeadline = [NSDate dateWithTimeIntervalSinceNow:24 * 60 * 60];
        GSAwaitPrepareConditions(request, selector, original, transfer, asset, destination,
                                 prepareDeadline, YES);
    });
}
static void GSReplace(Class c, SEL s, IMP replacement) {
    Method m = class_getInstanceMethod(c, s);
    if (!class_addMethod(c, s, replacement, method_getTypeEncoding(m)))
        method_setImplementation(class_getInstanceMethod(c, s), replacement);
}
static void GSFinish(id request, BOOL success) {
    GSBackupTransfer *t = objc_getAssociatedObject(request, &GSTransferKey);
    @synchronized(GSLock) {
        if (!t || t.finished)
            return;
        t.finished = YES;
        if (success)
            t.progress = 1;
        if (t.reconciling && !t.cancelled)
            [GSReconciling removeObject:t.localID];
        if (t.reconciling)
            GSCount(success ? @"nativeReconciled" : @"reconcileFailed");
    }
}
static void GSBindCompletion(Class c, BOOL live) {
    SEL s = NSSelectorFromString(live ? @"didCompleteWithError:resultantMediaItem:"
                                      : GSPhotosAssetCompletion(c));
    IMP old = method_getImplementation(class_getInstanceMethod(c, s));
    if (live)
        GSReplace(c, s, imp_implementationWithBlock(^(id request, id error, id result) {
                      GSFinish(request, error == nil);
                      ((void (*)(id, SEL, id, id))old)(request, s, error, result);
                  }));
    else if (GSPhotosCompletionForClass(c) == GSPhotosCompletionCode)
        GSReplace(
            c, s,
            imp_implementationWithBlock(^(id request, BOOL success, id result, NSInteger code) {
                GSFinish(request, success);
                ((void (*)(id, SEL, BOOL, id, NSInteger))old)(request, s, success, result, code);
            }));
    else
        GSReplace(c, s,
                  imp_implementationWithBlock(^(id request, BOOL success, id result, id error) {
                      GSFinish(request, success && error == nil);
                      ((void (*)(id, SEL, BOOL, id, id))old)(request, s, success, result, error);
                  }));
}
static BOOL GSRequestClassMatches(Class c) {
    if (!c)
        return NO;
    return GSPhotosHasMethod(c, @"start", "v@:") && GSPhotosHasMethod(c, @"cancel", "v@:") &&
           GSPhotosHasMethod(c, @"shouldTimeout", "B@:") &&
           GSPhotosHasMethod(c, @"didStart", "B@:") && GSPhotosHasMethod(c, @"asset", "@@:") &&
           GSPhotosHasMethod(c, @"credentials", "@@:");
}
static void GSBindStart(Class c) {
    SEL s = NSSelectorFromString(@"start");
    IMP original = method_getImplementation(class_getInstanceMethod(c, s));
    GSReplace(c, s, imp_implementationWithBlock(^(id request) {
                  GSStart(request, s, original);
              }));
    SEL started = NSSelectorFromString(@"didStart");
    IMP oldStarted = method_getImplementation(class_getInstanceMethod(c, started));
    GSReplace(c, started, imp_implementationWithBlock(^BOOL(id request) {
                  GSBackupTransfer *t = objc_getAssociatedObject(request, &GSTransferKey);
                  return t && !t.reconciling && !t.cancelled
                             ? YES
                             : ((BOOL(*)(id, SEL))oldStarted)(request, started);
              }));
    SEL timeout = NSSelectorFromString(@"shouldTimeout");
    IMP oldTimeout = method_getImplementation(class_getInstanceMethod(c, timeout));
    GSReplace(c, timeout, imp_implementationWithBlock(^BOOL(id request) {
                  GSBackupTransfer *t = objc_getAssociatedObject(request, &GSTransferKey);
                  return t && !t.reconciling && !t.cancelled
                             ? NO
                             : ((BOOL(*)(id, SEL))oldTimeout)(request, timeout);
              }));
    SEL cancel = NSSelectorFromString(@"cancel");
    IMP oldCancel = method_getImplementation(class_getInstanceMethod(c, cancel));
    GSReplace(c, cancel, imp_implementationWithBlock(^(id request) {
                  GSBackupTransfer *t = objc_getAssociatedObject(request, &GSTransferKey);
                  BOOL cancelGo = GSUploadHostForeground();
                  NSString *jobToCancel = nil;
                  @synchronized(GSLock) {
                      if (t) {
                          if (t.reconciling && !t.finished && !t.cancelled)
                              [GSReconciling removeObject:t.localID];
                          if (!t.cancelled) {
                              t.cancelGo = cancelGo;
                              t.cancelled = YES;
                              if (cancelGo)
                                  jobToCancel = t.jobID;
                          }
                      }
                  }
                  // Background cancellation preserves the Go job for foreground resumption.
                  if (jobToCancel)
                      dispatch_async(GSPollQueue(), ^{
                          @autoreleasepool {
                              GSRequest(@{@"op" : @"cancel", @"id" : jobToCancel}, nil);
                          }
                      });
                  ((void (*)(id, SEL))oldCancel)(request, cancel);
              }));
}
static void GSBindProgress(Class c) {
    SEL selector = NSSelectorFromString(@"progress");
    if (!GSPhotosHasMethod(c, @"progress", "d@:") || !GSPhotosHasMethod(c, @"delegate", "@@:"))
        return;
    IMP original = method_getImplementation(class_getInstanceMethod(c, selector));
    // Live Photo progress is computed from native child uploads and has no setter.
    // Both request types expose Go's byte progress through the same native getter.
    GSReplace(c, selector, imp_implementationWithBlock(^double(id request) {
                  GSBackupTransfer *t = objc_getAssociatedObject(request, &GSTransferKey);
                  return t && !t.cancelled ? t.progress
                                           : ((double (*)(id, SEL))original)(request, selector);
              }));
}
static BOOL GSBlockNative(void) {
    BOOL active;
    @synchronized(GSLock) {
        active = GSReconciling.count > 0;
    }
    return GSNativeRoutingEnabled() || active;
}
static BOOL GSRejectNativePayload(id request) {
    if (GSBlockNative() || objc_getAssociatedObject(request, &GSTransferKey)) {
        GSCount(@"nativePayloadBlocked");
        GSFail(request, 4);
        return YES;
    }
    return NO;
}
static void GSGuard(id request, SEL selector, IMP original) {
    if (GSRejectNativePayload(request))
        return;
    ((void (*)(id, SEL))original)(request, selector);
}
static BOOL GSIsSupportedPayloadGuardMethod(Method m) {
    return GSPhotosMethodMatches(m, "v@:") || GSPhotosMethodMatches(m, "v@:@") ||
           GSPhotosMethodMatches(m, "v@:@@") || GSPhotosMethodMatches(m, "v@:@@@") ||
           GSPhotosMethodMatches(m, "v@:@@@@") || GSPhotosMethodMatches(m, "v@:@@q@@");
}
static BOOL GSBindPayloadGuardMethod(Class c, Method m) {
    SEL s = method_getName(m);
    IMP old = method_getImplementation(m);
    if (GSPhotosMethodMatches(m, "v@:")) {
        GSReplace(c, s, imp_implementationWithBlock(^(id request) {
                      if (!GSRejectNativePayload(request))
                          ((void (*)(id, SEL))old)(request, s);
                  }));
        return YES;
    }
    if (GSPhotosMethodMatches(m, "v@:@")) {
        GSReplace(c, s, imp_implementationWithBlock(^(id request, id a0) {
                      if (!GSRejectNativePayload(request))
                          ((void (*)(id, SEL, id))old)(request, s, a0);
                  }));
        return YES;
    }
    if (GSPhotosMethodMatches(m, "v@:@@")) {
        GSReplace(c, s, imp_implementationWithBlock(^(id request, id a0, id a1) {
                      if (!GSRejectNativePayload(request))
                          ((void (*)(id, SEL, id, id))old)(request, s, a0, a1);
                  }));
        return YES;
    }
    if (GSPhotosMethodMatches(m, "v@:@@@")) {
        GSReplace(c, s, imp_implementationWithBlock(^(id request, id a0, id a1, id a2) {
                      if (!GSRejectNativePayload(request))
                          ((void (*)(id, SEL, id, id, id))old)(request, s, a0, a1, a2);
                  }));
        return YES;
    }
    if (GSPhotosMethodMatches(m, "v@:@@@@")) {
        GSReplace(c, s, imp_implementationWithBlock(^(id request, id a0, id a1, id a2, id a3) {
                      if (!GSRejectNativePayload(request))
                          ((void (*)(id, SEL, id, id, id, id))old)(request, s, a0, a1, a2, a3);
                  }));
        return YES;
    }
    if (GSPhotosMethodMatches(m, "v@:@@q@@")) {
        GSReplace(
            c, s,
            imp_implementationWithBlock(^(id request, id a0, id a1, int64_t size, id a2, id a3) {
                if (!GSRejectNativePayload(request))
                    ((void (*)(id, SEL, id, id, int64_t, id, id))old)(request, s, a0, a1, size, a2,
                                                                      a3);
            }));
        return YES;
    }
    return NO;
}
static BOOL GSBindBackground(Class c) {
    BOOL objectError = GSPhotosHasMethod(c, @"handleError:", "v@:@");
    if (!GSRequestClassMatches(c) || !GSPhotosHasMethod(c, @"finishUpload", "v@:") ||
        !GSPhotosHasMethod(c, @"blueprintDidComplete:mediaItem:error:", "v@:B@@") ||
        (!objectError && !GSPhotosHasMethod(c, @"handleErrorWithCode:", "v@:q")))
        return NO;
    // Dynamically discover every beginUpload* / scottyServiceUpload* payload
    // entry point on the class so selector renames (such as data: -> fetchResult:)
    // or newly added background payload branches are automatically guarded.
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(c, &methodCount);
    NSMutableArray<NSValue *> *payloadMethods = [NSMutableArray array];
    for (unsigned int i = 0; i < methodCount; i++) {
        const char *selName = sel_getName(method_getName(methods[i]));
        if ((strncmp(selName, "beginUpload", 11) == 0 ||
             strncmp(selName, "scottyServiceUpload", 19) == 0) &&
            GSIsSupportedPayloadGuardMethod(methods[i]))
            [payloadMethods addObject:[NSValue valueWithPointer:methods[i]]];
    }
    if (methods)
        free(methods);
    if (!payloadMethods.count)
        return NO;
    GSBindStart(c);
    GSBindProgress(c);
    // Existence matches finish directly; they never invoke blueprint completion.
    SEL finish = NSSelectorFromString(@"finishUpload");
    IMP oldFinish = method_getImplementation(class_getInstanceMethod(c, finish));
    GSReplace(c, finish, imp_implementationWithBlock(^(id request) {
                  GSFinish(request, YES);
                  ((void (*)(id, SEL))oldFinish)(request, finish);
              }));
    SEL failure = NSSelectorFromString(objectError ? @"handleError:" : @"handleErrorWithCode:");
    IMP oldFailure = method_getImplementation(class_getInstanceMethod(c, failure));
    if (objectError)
        GSReplace(c, failure, imp_implementationWithBlock(^(id request, id error) {
                      GSFinish(request, NO);
                      ((void (*)(id, SEL, id))oldFailure)(request, failure, error);
                  }));
    else
        GSReplace(c, failure, imp_implementationWithBlock(^(id request, NSInteger code) {
                      GSFinish(request, NO);
                      ((void (*)(id, SEL, NSInteger))oldFailure)(request, failure, code);
                  }));
    SEL blueprint = NSSelectorFromString(@"blueprintDidComplete:mediaItem:error:");
    IMP oldBlueprint = method_getImplementation(class_getInstanceMethod(c, blueprint));
    GSReplace(c, blueprint,
              imp_implementationWithBlock(^(id request, BOOL success, id result, id error) {
                  GSFinish(request, success && error == nil);
                  ((void (*)(id, SEL, BOOL, id, id))oldBlueprint)(request, blueprint, success,
                                                                  result, error);
              }));
    for (NSValue *val in payloadMethods)
        GSBindPayloadGuardMethod(c, (Method)val.pointerValue);
    return YES;
}
static void GSBindScotty(void) {
    Class c = GSPhotosResolveClass(@"ScottyUploadServiceImpl", @"ScottyUploadServiceImpl");
    SEL s = NSSelectorFromString(@"uploadWithAsset:shouldAllowCellular:useBackgroundSession:start:"
                                 @"progress:onDataReleased:completionHandler:");
    Method m = class_getInstanceMethod(c, s);
    if (GSPhotosMethodMatches(m, "v@:@BB@?@?@?@?")) {
        IMP old = method_getImplementation(m);
        GSReplace(c, s,
                  imp_implementationWithBlock(^(id service, id asset, BOOL cellular,
                                                BOOL background, id start, id progress, id released,
                                                void (^done)(id, id)) {
                      if (!GSBlockNative()) {
                          ((void (*)(id, SEL, id, BOOL, BOOL, id, id, id, id))old)(
                              service, s, asset, cellular, background, start, progress, released,
                              done);
                          return;
                      }
                      GSCount(@"nativePayloadBlocked");
                      if (released)
                          ((void (^)(void))released)();
                      if (done)
                          done(nil, [NSError errorWithDomain:@"GoToHP.Backup" code:4 userInfo:nil]);
                  }));
    }
    SEL stateless = NSSelectorFromString(
        @"statelessUploadWithAsset:shouldAllowCellular:progress:completionHandler:");
    m = class_getInstanceMethod(c, stateless);
    if (GSPhotosMethodMatches(m, "v@:@B@?@?")) {
        IMP old = method_getImplementation(m);
        GSReplace(c, stateless,
                  imp_implementationWithBlock(^(id service, id asset, BOOL cellular, id progress,
                                                void (^done)(id, id)) {
                      if (!GSBlockNative()) {
                          ((void (*)(id, SEL, id, BOOL, id, id))old)(service, stateless, asset,
                                                                     cellular, progress, done);
                          return;
                      }
                      GSCount(@"nativePayloadBlocked");
                      if (done)
                          done(nil, [NSError errorWithDomain:@"GoToHP.Backup" code:4 userInfo:nil]);
                  }));
    }
}
static BOOL GSHasBoundAncestor(Class cls, NSSet<NSValue *> *bound) {
    for (Class cursor = class_getSuperclass(cls); cursor; cursor = class_getSuperclass(cursor)) {
        if ([bound containsObject:[NSValue valueWithPointer:(const void *)cursor]])
            return YES;
    }
    return NO;
}
void GSInstallBackupRequests(void) {
    if (GSInstalled || !GSIsGooglePhotos() || !GSPhotosHostSupported())
        return;
    Class asset = GSPhotosResolveClass(@"GMUAssetUploadRequest", @"GMUAssetUploadRequest"),
          live = GSPhotosResolveClass(@"GMULivePhotoSingleUploadRequest",
                                      @"GMULivePhotoSingleUploadRequest"),
          base = GSPhotosResolveClass(@"GMUUploadRequest", @"GMUUploadRequest");
    if (!GSRequestClassMatches(asset) || !GSRequestClassMatches(live))
        return;
    Method fetch = class_getInstanceMethod(base, NSSelectorFromString(@"startFetcher"));
    if (!GSPhotosMethodMatches(fetch, "v@:"))
        return;
    if (GSPhotosCompletionForClass(asset) == GSPhotosCompletionUnavailable)
        return;
    Method ac =
               class_getInstanceMethod(asset, NSSelectorFromString(GSPhotosAssetCompletion(asset))),
           lc = class_getInstanceMethod(
               live, NSSelectorFromString(@"didCompleteWithError:resultantMediaItem:"));
    if (!GSPhotosMethodMatches(ac, GSPhotosAssetCompletionABI(asset)) ||
        !GSPhotosMethodMatches(lc, "v@:@@"))
        return;
    GSLock = [NSObject new];
    GSCounts = [NSMutableDictionary dictionary];
    GSReconciling = [NSCountedSet new];
    NSMutableSet<NSValue *> *bound = [NSMutableSet set];
    GSBindStart(asset);
    GSBindStart(live);
    GSBindCompletion(asset, NO);
    GSBindCompletion(live, YES);
    GSBindProgress(asset);
    GSBindProgress(live);
    [bound addObject:[NSValue valueWithPointer:(const void *)asset]];
    [bound addObject:[NSValue valueWithPointer:(const void *)live]];
    Class background = GSPhotosResolveClass(@"GMUBackgroundAssetUploadRequest",
                                            @"GMUBackgroundAssetUploadRequest");
    if (GSBindBackground(background))
        [bound addObject:[NSValue valueWithPointer:(const void *)background]];
    Class liveUpload =
        GSPhotosResolveClass(@"GMULivePhotoUploadRequest", @"GMULivePhotoUploadRequest");
    if (GSRequestClassMatches(liveUpload) &&
        GSPhotosHasMethod(liveUpload, @"didCompleteWithError:resultantMediaItem:", "v@:@@")) {
        GSBindStart(liveUpload);
        GSBindCompletion(liveUpload, YES);
        GSBindProgress(liveUpload);
        [bound addObject:[NSValue valueWithPointer:(const void *)liveUpload]];
    }
    // Discover any newly introduced GMU*UploadRequest classes that satisfy the
    // request and completion contracts without inheriting from an already-bound class.
    unsigned int classCount = 0;
    Class *allClasses = objc_copyClassList(&classCount);
    for (unsigned int i = 0; i < classCount; i++) {
        Class cls = allClasses[i];
        if (cls == base)
            continue;
        const char *raw = class_getName(cls);
        size_t len = raw ? strlen(raw) : 0;
        if (len <= 16 || strncmp(raw, "GMU", 3) != 0 ||
            strcmp(raw + len - 13, "UploadRequest") != 0)
            continue;
        NSValue *key = [NSValue valueWithPointer:(const void *)cls];
        if ([bound containsObject:key] || GSHasBoundAncestor(cls, bound) ||
            !GSRequestClassMatches(cls))
            continue;
        if (GSBindBackground(cls)) {
            [bound addObject:key];
        } else if (GSPhotosCompletionForClass(cls) != GSPhotosCompletionUnavailable) {
            GSBindStart(cls);
            GSBindCompletion(cls, NO);
            GSBindProgress(cls);
            [bound addObject:key];
        } else if (GSPhotosHasMethod(cls, @"didCompleteWithError:resultantMediaItem:", "v@:@@")) {
            GSBindStart(cls);
            GSBindCompletion(cls, YES);
            GSBindProgress(cls);
            [bound addObject:key];
        }
    }
    if (allClasses)
        free(allClasses);
    SEL s = NSSelectorFromString(@"startFetcher");
    IMP original = method_getImplementation(fetch);
    GSReplace(base, s, imp_implementationWithBlock(^(id request) {
                  GSGuard(request, s, original);
              }));
    Class media = GSPhotosResolveClass(@"GMUUploadMediaRequest", @"GMUUploadMediaRequest");
    SEL cnde = NSSelectorFromString(@"startCNDEUpload");
    Method cm = class_getInstanceMethod(media, cnde);
    if (GSPhotosMethodMatches(cm, "v@:")) {
        IMP old = method_getImplementation(cm);
        GSReplace(media, cnde, imp_implementationWithBlock(^(id request) {
                      GSGuard(request, cnde, old);
                  }));
    }
    GSBindScotty();
    GSInstalled = YES;
}
