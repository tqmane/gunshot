#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <assert.h>
#include <stdlib.h>
#import "../Jailed/SideloadAppGroups.m"

static NSString *Host = @"GooglePhotos", *Version = @"9.50.0";
static NSMutableDictionary<NSString *, NSURL *> *EntitledGroups;
static NSUInteger NativeContainerLookups;
static NSUInteger DeallocatedUploaders;
static NSUInteger UploadInvocations;

static id MainBundle(id object, SEL selector) {
    return object;
}
static id BundleInfo(id object, SEL selector, id key) {
    if ([key isEqual:@"CFBundleExecutable"])
        return Host;
    if ([key isEqual:@"CFBundleShortVersionString"])
        return Version;
    return nil;
}
static NSURL *FixtureContainerURL(id object, SEL selector, NSString *groupIdentifier) {
    NativeContainerLookups++;
    return groupIdentifier ? EntitledGroups[groupIdentifier] : nil;
}
static long BadABI(id object, SEL selector, id arg) {
    return 0;
}
static long BadUploaderABI(id object, SEL selector, id a, id b, id c) {
    return 0;
}

@interface GSARIFileUtilityFixture : NSObject
- (int)fileDescriptorForUploader;
@end
@implementation GSARIFileUtilityFixture
- (int)fileDescriptorForUploader {
    return 42;
}
@end

@interface GSARIUploaderFixture : NSObject
@property (nonatomic, strong) id service;
@property (nonatomic, strong) id fileUtility;
@property (nonatomic, strong) id queue;
@property (nonatomic) int observedFD;
- (instancetype)initWithService:(id)service fileUtility:(id)fileUtility queue:(id)queue;
@end
@implementation GSARIUploaderFixture
- (instancetype)initWithService:(id)service fileUtility:(id)fileUtility queue:(id)queue {
    // Mirrors real GooglePhotos ARIUploader: messaging a nil _fileUtility returns 0,
    // which wraps fd 0 (guarded Skywalk socket) in NSFileHandle and triggers EXC_GUARD on close(0).
    assert(fileUtility != nil && "nil fileUtility would message nil -> fd 0 -> EXC_GUARD");
    if ((self = [super init])) {
        self.service = service;
        self.fileUtility = fileUtility;
        self.queue = queue;
        self.observedFD = [fileUtility fileDescriptorForUploader];
    }
    return self;
}
- (void)dealloc {
    DeallocatedUploaders++;
}
@end

@interface GSARIFutureUploaderFixture : NSObject {
  @public
    id _fileUtility;
}
- (instancetype)initWithFutureConfig:(id)config fileUtility:(id)fileUtility;
- (void)uploadNext;
- (void)uploadWithMinimumIntervalSeconds:(NSInteger)seconds;
@end
@implementation GSARIFutureUploaderFixture
- (instancetype)initWithFutureConfig:(id)config fileUtility:(id)fileUtility {
    (void)config;
    if ((self = [super init]))
        _fileUtility = fileUtility;
    return self;
}
- (void)uploadNext {
    assert(_fileUtility != nil && "uploadNext reached with nil _fileUtility -> fd 0 EXC_GUARD");
    UploadInvocations++;
}
- (void)uploadWithMinimumIntervalSeconds:(NSInteger)seconds {
    (void)seconds;
    assert(_fileUtility != nil && "uploadWithMinimumIntervalSeconds reached with nil _fileUtility");
    UploadInvocations++;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *mode = argc > 1 ? @(argv[1]) : @"modern";
        unsetenv("LC_HOME_PATH");
        if ([mode isEqual:@"livecontainer"])
            setenv("LC_HOME_PATH", "/fixture/guest", 1);
        if ([mode isEqual:@"wrong-host"])
            Host = @"OtherApp";
        if ([mode isEqual:@"legacy"])
            Version = @"7.20.2";

        NSURL *sandbox =
            [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                       stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                       isDirectory:YES];
        NSURL *entitled = [sandbox URLByAppendingPathComponent:@"entitled-group" isDirectory:YES];
        assert([NSFileManager.defaultManager createDirectoryAtURL:entitled
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil]);
        GSAppGroupsOverrideRoot = [sandbox URLByAppendingPathComponent:@"GoToHP-AppGroups"
                                                           isDirectory:YES];
        EntitledGroups = [NSMutableDictionary dictionaryWithObject:entitled
                                                            forKey:@"group.com.google.entitled"];

        Method mainMethod = class_getClassMethod(NSBundle.class, @selector(mainBundle));
        method_setImplementation(mainMethod, (IMP)MainBundle);
        class_addMethod(object_getClass(NSBundle.class), @selector(objectForInfoDictionaryKey:),
                        (IMP)BundleInfo, "@24@0:8@16");

        SEL containerSel = @selector(containerURLForSecurityApplicationGroupIdentifier:);
        Method containerMethod = class_getInstanceMethod(NSFileManager.class, containerSel);
        assert(containerMethod);
        if ([mode isEqual:@"container-abi"]) {
            Class badManager = objc_allocateClassPair(NSObject.class, "GSBadFileManagerABI", 0);
            assert(badManager);
            class_addMethod(badManager, containerSel, (IMP)BadABI, "q24@0:8@16");
            objc_registerClassPair(badManager);
            GSAppGroupsOverrideManagerClass = badManager;
        } else
            method_setImplementation(containerMethod, (IMP)FixtureContainerURL);

        Class uploaderClass = Nil;
        if ([mode isEqual:@"ari-init-renamed"]) {
            uploaderClass = objc_allocateClassPair(
                GSARIFutureUploaderFixture.class, "_TtC24Photos_ARI_MovedModuleV311ARIUploader", 0);
            assert(uploaderClass);
            objc_registerClassPair(uploaderClass);
        } else if (![mode isEqual:@"missing-ari"]) {
            uploaderClass = objc_allocateClassPair(GSARIUploaderFixture.class, "ARIUploader", 0);
            assert(uploaderClass);
            if ([mode isEqual:@"ari-abi"])
                class_addMethod(uploaderClass,
                                NSSelectorFromString(@"initWithService:fileUtility:queue:"),
                                (IMP)BadUploaderABI, "q40@0:8@16@24@32");
            objc_registerClassPair(uploaderClass);
        }

        BOOL skip = [@[ @"livecontainer", @"wrong-host" ] containsObject:mode];
        BOOL containerOK = !skip && ![mode isEqual:@"container-abi"];
        BOOL ariOK = !skip && uploaderClass && ![mode isEqual:@"ari-abi"];

        GSInstallSideloadAppGroups();
        GSInstallSideloadAppGroups();

        NSDictionary *snap = GSSideloadAppGroupsSnapshot();
        assert([snap[@"containerHook"] boolValue] == containerOK);
        assert([snap[@"ariUploaderGuard"] boolValue] == ariOK);
        assert(![snap[@"fallbackUsed"] boolValue] && ![snap[@"ariGuardTriggered"] boolValue]);
        assert([snap[@"fallbackGroupCount"] unsignedIntegerValue] == 0);

        if (containerOK) {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSURL *native =
                [fm containerURLForSecurityApplicationGroupIdentifier:@"group.com.google.entitled"];
            assert([native.path isEqual:entitled.path]);
            assert(![GSSideloadAppGroupsSnapshot()[@"fallbackUsed"] boolValue]);

            NSUInteger lookupsBefore = NativeContainerLookups;
            NSURL *first =
                [fm containerURLForSecurityApplicationGroupIdentifier:@"group.com.google.common"];
            assert(first != nil && [fm fileExistsAtPath:first.path]);
            assert([first.path hasPrefix:GSAppGroupsOverrideRoot.path]);
            assert(NativeContainerLookups == lookupsBefore + 1);

            NSURL *second =
                [fm containerURLForSecurityApplicationGroupIdentifier:@"group.com.google.common"];
            assert([second.path isEqual:first.path]);
            assert(NativeContainerLookups == lookupsBefore + 1);

            NSNumber *excluded = nil;
            assert([GSAppGroupsOverrideRoot getResourceValue:&excluded
                                                      forKey:NSURLIsExcludedFromBackupKey
                                                       error:nil]);
            assert(excluded.boolValue);

            NSDictionary *attrs = [fm attributesOfItemAtPath:first.path error:nil];
            assert(([attrs[NSFilePosixPermissions] unsignedShortValue] & 0777) == 0700);

            for (NSString *bad in @[ @"", @".", @"..", @"../escape", @"group/../../escape" ]) {
                NSURL *rejected = [fm containerURLForSecurityApplicationGroupIdentifier:bad];
                assert(rejected == nil);
            }
            assert([GSSideloadAppGroupsSnapshot()[@"fallbackUsed"] boolValue]);
            assert([GSSideloadAppGroupsSnapshot()[@"fallbackGroupCount"] unsignedIntegerValue] ==
                   1);
        }

        if ([mode isEqual:@"ari-init-renamed"]) {
            GSARIFutureUploaderFixture *broken =
                [(GSARIFutureUploaderFixture *)[uploaderClass alloc] initWithFutureConfig:@"cfg"
                                                                              fileUtility:nil];
            [broken uploadNext];
            [broken uploadWithMinimumIntervalSeconds:30];
            assert(UploadInvocations == 0);
            assert([GSSideloadAppGroupsSnapshot()[@"ariGuardTriggered"] boolValue]);

            GSARIFutureUploaderFixture *working =
                [(GSARIFutureUploaderFixture *)[uploaderClass alloc]
                    initWithFutureConfig:@"cfg"
                             fileUtility:[GSARIFileUtilityFixture new]];
            [working uploadNext];
            [working uploadWithMinimumIntervalSeconds:30];
            assert(UploadInvocations == 2);
        } else if (ariOK) {
            __weak id weakBlocked = nil;
            @autoreleasepool {
                id instance = [(GSARIUploaderFixture *)[uploaderClass alloc] initWithService:@"svc"
                                                                                 fileUtility:nil
                                                                                       queue:@"q"];
                weakBlocked = instance;
                assert(instance == nil);
            }
            assert(weakBlocked == nil && DeallocatedUploaders == 1);
            assert([GSSideloadAppGroupsSnapshot()[@"ariGuardTriggered"] boolValue]);

            __weak GSARIUploaderFixture *weakValid = nil;
            @autoreleasepool {
                GSARIUploaderFixture *valid = nil;
                @autoreleasepool {
                    valid = [(GSARIUploaderFixture *)[uploaderClass alloc]
                        initWithService:@"svc"
                            fileUtility:[GSARIFileUtilityFixture new]
                                  queue:@"q"];
                    weakValid = valid;
                }
                assert(valid != nil && valid.observedFD == 42 && [valid.service isEqual:@"svc"]);
                assert(DeallocatedUploaders == 1);
            }
            assert(weakValid == nil && DeallocatedUploaders == 2);
        }

        [NSFileManager.defaultManager removeItemAtURL:sandbox error:nil];
        NSLog(@"PASS sideload App Group virtualization, backup exclusion, cache & multi-layer "
              @"ARIUploader fd-0 guard (%@)",
              mode);
    }
}
