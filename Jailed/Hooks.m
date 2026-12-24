#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "../UI/GSPanel.h"
#import "../UI/GSAccountMenu.h"
#import "../Native/GSNativeRouting.h"
#import "../Native/GSPhotosIntegration.h"
#import "../Native/GSAccountConnection.h"
#import "../Native/GSUploadMonitor.h"
#import "SideloadAppGroups.h"
#import "SideloadKeychain.h"
#import "SideloadIdentity.h"

// Independent Objective-C hooks; the deb also ships Substrate for injector compatibility.
static void *(*GSOriginalActivityInit)(void *, SEL, NSArray *, NSArray *);
static id GSActivityInit(NS_CONSUMED id object, SEL selector, NSArray *items,
                         NSArray *activities) NS_RETURNS_RETAINED {
    NSMutableArray *all = activities ? [activities mutableCopy] : [NSMutableArray array];
    GSUploadActivity *upload = [GSUploadActivity new];
    if ([upload canPerformWithActivityItems:items])
        [all addObject:upload];
    void *raw = (__bridge_retained void *)object;
    return (__bridge_transfer id)GSOriginalActivityInit(raw, selector, items, all);
}
__attribute__((constructor)) static void GSLoadJailed(void) {
    @autoreleasepool {
        GSInstallSideloadAppGroups();
        GSInstallSideloadIdentity();
        GSInstallSideloadKeychain(); // SSO reads its Keychain mode during initialization.
        // LC's guest bundle is resolved lazily on the main queue, after guest setup.
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *executable =
                [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"];
            if (![executable isEqualToString:@"GooglePhotos"])
                return;
            // Recheck after host frameworks / the LiveContainer guest have initialized.
            GSInstallSideloadAppGroups();
            GSInstallSideloadIdentity();
            GSInstallSideloadKeychain();
            GSStartAccountConnection();
            [NSNotificationCenter.defaultCenter
                addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
                            GSResumeAccountConnection();
                        }];
            GSInstallAccountMenu();
            GSStartBackupIntegration();
            Method activity = class_getInstanceMethod(UIActivityViewController.class,
                                                      @selector(initWithActivityItems:
                                                                applicationActivities:));
            if (activity)
                GSOriginalActivityInit =
                    (void *)method_setImplementation(activity, (IMP)GSActivityInit);
        });
    }
}
