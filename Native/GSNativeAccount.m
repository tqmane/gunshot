#import "../Shared/GSPhotosRuntime.h"
#import "GSNativeAccount.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdlib.h>
#include <string.h>

@interface GSAccountSource : NSObject
@property (atomic, weak) id manager;
@end
@implementation GSAccountSource
@end
static GSAccountSource *GSSource;
static id (*GSViewingAccountOriginal)(id, SEL);
static id GSViewingAccount(id object, SEL selector) {
    GSSource.manager = object;
    return GSViewingAccountOriginal(object, selector);
}
static id GSIdentity(id account) {
    if (!account)
        return nil;
    Class accountClass = GSPhotosResolveClass(@"PHSAccount", @"PHSAccount");
    if (accountClass && ![account isKindOfClass:accountClass])
        return nil;
    id identity = GSPhotosGetObject(account, @"ssoIdentity");
    if (!identity) {
        Ivar ivar = class_getInstanceVariable(object_getClass(account), "_ssoIdentity");
        const char *enc = ivar ? ivar_getTypeEncoding(ivar) : NULL;
        if (enc && enc[0] == '@')
            identity = object_getIvar(account, ivar);
    }
    if (!GSPhotosObjectHasMethod(identity, @"hasValidAuth", "B@:") ||
        !((BOOL(*)(id, SEL))objc_msgSend)(identity, NSSelectorFromString(@"hasValidAuth")))
        return nil;
    return identity;
}
NSDictionary *GSNativeAccountSummary(void) {
    if (!NSThread.isMainThread)
        return nil;
    id account = GSPhotosGetObject(GSSource.manager, @"viewingAccount");
    id identity = GSIdentity(account);
    NSString *email = GSPhotosGetObject(identity, @"userEmail"),
             *identifier = GSPhotosGetObject(identity, @"userID");
    if (![email isKindOfClass:NSString.class] || !email.length ||
        ![identifier isKindOfClass:NSString.class] || !identifier.length)
        return nil;
    return @{@"email" : email, @"identifier" : identifier};
}
BOOL GSNativeAccountMatches(id accountID) {
    if (!NSThread.isMainThread || !accountID)
        return NO;
    return [GSPhotosGetObject(GSPhotosGetObject(GSSource.manager, @"viewingAccount"), @"accountID")
        isEqual:accountID];
}
BOOL GSNativeIdentityMatches(NSString *identifier) {
    if (!NSThread.isMainThread || ![identifier isKindOfClass:NSString.class] || !identifier.length)
        return NO;
    return [GSNativeAccountSummary()[@"identifier"] isEqualToString:identifier];
}
void GSInstallNativeAccount(void) {
    if (GSSource ||
        ![[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"]
            isEqual:@"GooglePhotos"] ||
        !GSPhotosHostSupported())
        return;
    Class cls = GSPhotosResolveClass(@"PHSAccountManagerImpl", @"PHSAccountManagerImpl");
    Method method = class_getInstanceMethod(cls, NSSelectorFromString(@"viewingAccount"));
    if (!GSPhotosMethodMatches(method, "@@:"))
        return;
    GSSource = [GSAccountSource new];
    GSViewingAccountOriginal = (void *)method_setImplementation(method, (IMP)GSViewingAccount);
}
char *GSNativeBearer(const char *identifier) {
    @autoreleasepool {
        if (NSThread.isMainThread || !identifier)
            return NULL; // Never block the UI / SSO callback queue.
        NSString *expected = [NSString stringWithUTF8String:identifier];
        if (!expected.length)
            return NULL;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        NSObject *lock = [NSObject new];
        __block NSString *token = nil;
        __block BOOL finished = NO;
        void (^finish)(NSString *) = ^(NSString *value) {
            @synchronized(lock) {
                if (finished)
                    return;
                finished = YES;
                token = [value copy];
            }
            dispatch_semaphore_signal(ready);
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                if (![GSNativeAccountSummary()[@"identifier"] isEqual:expected]) {
                    finish(nil);
                    return;
                }
                id manager = GSSource.manager;
                id account = GSPhotosGetObject(manager, @"viewingAccount");
                id accountID = GSPhotosGetObject(account, @"accountID");
                id identity = GSIdentity(account);
                id photosSSO = GSPhotosGetObject(manager, @"photosSSOService");
                id baseSSO = GSPhotosGetObject(manager, @"ssoService")
                                 ?: GSPhotosGetObject(photosSSO, @"ssoService");
                id service = nil, subject = nil;
                NSString *factory = nil;
                NSArray<NSArray *> *candidates = @[
                    @[
                        photosSSO ?: NSNull.null,
                        @"fetcherAuthorizerForAccountID:scopes:", accountID ?: NSNull.null
                    ],
                    @[
                        photosSSO ?: NSNull.null,
                        @"authorizationForIdentity:scopes:", identity ?: NSNull.null
                    ],
                    @[
                        baseSSO ?: NSNull.null,
                        @"authorizationForIdentity:scopes:", identity ?: NSNull.null
                    ],
                    @[
                        baseSSO ?: NSNull.null,
                        @"fetcherAuthorizerForAccountID:scopes:", accountID ?: NSNull.null
                    ]
                ];
                for (NSArray *candidate in candidates) {
                    id svc = candidate[0] == NSNull.null ? nil : candidate[0];
                    NSString *sel = candidate[1];
                    id subj = candidate[2] == NSNull.null ? nil : candidate[2];
                    if (svc && subj && GSPhotosObjectHasMethod(svc, sel, "@@:@@")) {
                        service = svc;
                        factory = sel;
                        subject = subj;
                        break;
                    }
                }
                if (!service || !factory || !subject) {
                    finish(nil);
                    return;
                }
                id authorizer = ((id(*)(id, SEL, id, id))objc_msgSend)(
                    service, NSSelectorFromString(factory), subject,
                    @[ @"https://www.googleapis.com/auth/photos.native" ]);
                if (!GSPhotosObjectHasMethod(authorizer,
                                             @"authorizeRequest:completionHandler:", "v@:@@?")) {
                    finish(nil);
                    return;
                }
                // This request is only authorized, never sent. SSO owns refresh and its Keychain.
                NSMutableURLRequest *request = [NSMutableURLRequest
                    requestWithURL:[NSURL URLWithString:@"https://photos.googleapis.com/data/"
                                                        @"upload/uploadmedia/interactive"]];
                ((void (*)(id, SEL, id, id))objc_msgSend)(
                    authorizer, NSSelectorFromString(@"authorizeRequest:completionHandler:"),
                    request, ^(NSError *error) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            (void)
                                authorizer; // Keep the native authorizer alive until its callback completes.
                            if (error ||
                                ![GSNativeAccountSummary()[@"identifier"] isEqual:expected]) {
                                finish(nil);
                                return;
                            }
                            NSString *header = [request valueForHTTPHeaderField:@"Authorization"];
                            if (![header hasPrefix:@"Bearer "]) {
                                finish(nil);
                                return;
                            }
                            NSString *value = [header substringFromIndex:7];
                            if (!value.length || value.length > 32768 ||
                                [value
                                    rangeOfCharacterFromSet:NSCharacterSet
                                                                .whitespaceAndNewlineCharacterSet]
                                        .location != NSNotFound) {
                                finish(nil);
                                return;
                            }
                            finish(value);
                        });
                    });
            } @catch (NSException *exception) {
                finish(nil);
            } // No native error/exception description crosses the bridge.
        });
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) !=
            0) {
            @synchronized(lock) {
                finished = YES;
                token = nil;
            }
            return NULL;
        }
        @synchronized(lock) {
            return token ? strdup(token.UTF8String) : NULL;
        }
    }
}
