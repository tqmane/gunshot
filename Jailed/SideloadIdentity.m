#import "SideloadIdentity.h"
#import "../Shared/GSPhotosCompatibility.h"
#import <objc/message.h>
#include <stdatomic.h>
#include <stdlib.h>

static NSString *GSInstalledBundleID;
static id (*GSOriginalApplicationIdentifier)(id, SEL);
static id (*GSOriginalSSOBundleID)(id, SEL);
static atomic_bool GSApplicationIdentityUsed, GSBundleIdentityUsed;

static BOOL GSMatchesPhotosClient(id client) {
    if (![client isKindOfClass:NSString.class] || ![client length])
        return NO;
    if ([client
            isEqual:@"278930400967-s7eptfh2d81vvi86kptt63pfa0o5usjt.apps.googleusercontent.com"])
        return YES;
    // Discover rotated or future OAuth client IDs directly from Info.plist URL schemes
    // (com.google.sso.<prefix> / com.googleusercontent.apps.<prefix>) so updates do not
    // require hardcoding a new client string.
    id urlTypes = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleURLTypes"];
    if (![urlTypes isKindOfClass:NSArray.class])
        return NO;
    for (id entry in (NSArray *)urlTypes) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        id schemes = ((NSDictionary *)entry)[@"CFBundleURLSchemes"];
        if (![schemes isKindOfClass:NSArray.class])
            continue;
        for (id rawScheme in (NSArray *)schemes) {
            if (![rawScheme isKindOfClass:NSString.class])
                continue;
            NSString *scheme = rawScheme;
            for (NSString *prefix in @[ @"com.google.sso.", @"com.googleusercontent.apps." ]) {
                if ([scheme hasPrefix:prefix] && scheme.length > prefix.length) {
                    NSString *clientPrefix = [scheme substringFromIndex:prefix.length];
                    NSString *derived =
                        [clientPrefix stringByAppendingString:@".apps.googleusercontent.com"];
                    if ([client isEqualToString:derived])
                        return YES;
                }
            }
        }
    }
    return NO;
}

static id GSApplicationIdentifier(id object, SEL selector) {
    id value = GSOriginalApplicationIdentifier(object, selector);
    if (![value isEqual:GSInstalledBundleID])
        return value;
    id client = ((id(*)(id, SEL))objc_msgSend)(object, NSSelectorFromString(@"clientID"));
    if (!GSMatchesPhotosClient(client))
        return value;
    atomic_store(&GSApplicationIdentityUsed, YES);
    return @"com.google.photos";
}
static id GSSSOBundleID(id object, SEL selector) {
    id value = GSOriginalSSOBundleID(object, selector);
    if (![value isEqual:GSInstalledBundleID])
        return value;
    atomic_store(&GSBundleIdentityUsed, YES);
    return @"com.google.photos";
}
void GSInstallSideloadIdentity(void) {
    const char *liveContainer = getenv("LC_HOME_PATH");
    if ((liveContainer && *liveContainer) || !GSPhotosHostSupported())
        return;
    id identifier = NSBundle.mainBundle.bundleIdentifier;
    if (![identifier isKindOfClass:NSString.class] || ![identifier length] ||
        [identifier isEqual:@"com.google.photos"])
        return;
    @synchronized(NSBundle.class) {
        if (!GSInstalledBundleID)
            GSInstalledBundleID = [identifier copy];
        Class configuration = GSPhotosResolveClass(@"SSOConfiguration", @"SSOConfiguration");
        if (!GSOriginalApplicationIdentifier &&
            GSPhotosHasMethod(configuration, @"applicationIdentifier", "@@:") &&
            GSPhotosHasMethod(configuration, @"clientID", "@@:")) {
            SEL selector = NSSelectorFromString(@"applicationIdentifier");
            Method method = class_getInstanceMethod(configuration, selector);
            GSOriginalApplicationIdentifier = (void *)method_getImplementation(method);
            // AuthAdvice reads this getter after GIK configuration, including later overrides.
            class_replaceMethod(configuration, selector, (IMP)GSApplicationIdentifier,
                                method_getTypeEncoding(method));
        }
        // Optional newer SSO entry point (ObjC or relocated Swift module).
        Class service = GSPhotosResolveClass(@"SSOBundleIdServiceImpl", @"SSOBundleIdServiceImpl");
        if (!service)
            service = GSPhotosResolveClass(nil, @"BundleIdServiceImpl");
        if (!GSOriginalSSOBundleID && GSPhotosHasMethod(service, @"bundleId", "@@:")) {
            SEL selector = NSSelectorFromString(@"bundleId");
            Method method = class_getInstanceMethod(service, selector);
            GSOriginalSSOBundleID = (void *)method_getImplementation(method);
            class_replaceMethod(service, selector, (IMP)GSSSOBundleID,
                                method_getTypeEncoding(method));
        }
    }
}
NSDictionary *GSSideloadIdentitySnapshot(void) {
    // Status only: no installed identifier, client state, challenge, URL or credentials.
    return @{
        @"configurationHook" : @(GSOriginalApplicationIdentifier != NULL),
        @"bundleServiceHook" : @(GSOriginalSSOBundleID != NULL),
        @"configurationUsed" : @(atomic_load(&GSApplicationIdentityUsed)),
        @"bundleServiceUsed" : @(atomic_load(&GSBundleIdentityUsed))
    };
}
