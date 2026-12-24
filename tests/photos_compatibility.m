#import "../Shared/GSPhotosRuntime.h"
#include <assert.h>

static id version;
static NSString *executable = @"GooglePhotos";

@interface FixtureBundle : NSObject
@end
@implementation FixtureBundle
- (id)objectForInfoDictionaryKey:(NSString *)key {
    return [key isEqual:@"CFBundleExecutable"] ? executable : version;
}
@end

static id Bundle(id object, SEL selector) {
    (void)object;
    (void)selector;
    return [FixtureBundle new];
}
static void Done(id object, SEL selector, BOOL success, id result, id error) {
    (void)object;
    (void)selector;
    (void)success;
    (void)result;
    (void)error;
}
static id ObjectValue(id object, SEL selector) {
    (void)object;
    (void)selector;
    return @"fixture";
}
static Class Fixture(const char *name, const char *selector, const char *abi) {
    Class cls = objc_allocateClassPair(NSObject.class, name, 0);
    if (selector)
        class_addMethod(cls, sel_registerName(selector), (IMP)Done, abi);
    objc_registerClassPair(cls);
    return cls;
}

int main(void) {
    @autoreleasepool {
        method_setImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)),
                                 (IMP)Bundle);
        Class legacy =
            Fixture("LegacyCompletion",
                    "didCompleteWithSuccess:resultantMediaItem:errorCode:", "v36@0:8B16@20q28");
        Class modern =
            Fixture("ModernCompletion",
                    "didCompleteWithSuccess:resultantMediaItem:error:", "v36@0:8B16@20@28");
        Class annotated =
            Fixture("AnnotatedModernCompletion", "didCompleteWithSuccess:resultantMediaItem:error:",
                    "v40@0:8B16@\"PHSMediaItem\"24@\"NSError\"32");
        Class wrong =
            Fixture("WrongCompletion",
                    "didCompleteWithSuccess:resultantMediaItem:error:", "v36@0:8B16@20q28");
        Class absent = Fixture("MissingCompletion", NULL, NULL);

        // Zero version pinning: arbitrary, missing, or future version strings never disable hooks.
        for (id value in @[
                 @123, NSNull.null, @"", @"1.0.0", @"7.20.1", @"7.20.2", @"7.50", @"7.92.0", @"8.0",
                 @"8.4.0", @"9.99.0", @"120.4.1", @"unknown"
             ]) {
            version = value;
            assert(GSPhotosHostSupported());
            assert(GSPhotosCompletionForClass(legacy) == GSPhotosCompletionCode);
            assert(GSPhotosCompletionForClass(modern) == GSPhotosCompletionObject);
            assert(GSPhotosCompletionForClass(annotated) == GSPhotosCompletionObject);
            assert(GSPhotosCompletionForClass(wrong) == GSPhotosCompletionUnavailable);
            assert(GSPhotosCompletionForClass(absent) == GSPhotosCompletionUnavailable);
        }

        // Normalized ABI matching tolerates frame-offset changes, qualifiers, renamed ObjC
        // parameter classes, and extended block signatures while rejecting real ABI mismatches.
        assert(GSPhotosEncodingMatches(
            "v64@0:8@\"GMUAssetPayload\"16B24B28@?<v@?B>32@?<v@?d>40@?<v@?>48@?<v@?@\"NSData\"@"
            "\"NSError\">56",
            "v@:@BB@?@?@?@?"));
        assert(GSPhotosEncodingMatches("rn^v24@0:8o^@\"NSError\"16", "^v@:^@"));
        assert(GSPhotosEncodingMatches("{CGSize=dd}16@0:8", "{CGSize=dd}@:"));
        assert(!GSPhotosEncodingMatches("{CGPoint=dd}16@0:8", "{CGSize=dd}@:"));
        assert(!GSPhotosEncodingMatches("q16@0:8", "@@:"));
        assert(!GSPhotosEncodingMatches("C16@0:8", "B@:"));
        assert(!GSPhotosEncodingMatches("v24@0:8@16", "v@:@@"));
        assert(!GSPhotosEncodingMatches("@?16@0:8", "@@:"));

        // Swift mangled class resolution tolerates Bazel module moves, digit-ending module names,
        // and private-file contexts without matching unrelated prefixes or suffixes.
        Class movedSwift =
            Fixture("_TtC28Photos_Relocated_UploadModV223ScottyUploadServiceImpl", NULL, NULL);
        Class privateSwift = Fixture(
            "_TtC18Photos_Private_ModP33_0123456789ABCDEF0123456789ABCDEF19PrivateSwiftService",
            NULL, NULL);
        (void)Fixture("_TtC18Photos_OtherModule28ScottyUploadServiceImplExtra", NULL, NULL);
        assert(GSPhotosResolveClass(@"NonExistentLegacyName", @"ScottyUploadServiceImpl") ==
               movedSwift);
        assert(GSPhotosResolveClass(nil, @"PrivateSwiftService") == privateSwift);
        assert(GSPhotosResolveClass(nil, @"ScottyUploadService") == Nil);

        // Shared private getter accepts annotated return classes and rejects bad return ABIs.
        class_addMethod(modern, sel_registerName("value"), (IMP)ObjectValue, "@\"NSString\"16@0:8");
        class_addMethod(wrong, sel_registerName("value"), (IMP)ObjectValue, "q16@0:8");
        assert([GSPhotosGetObject([modern new], @"value") isEqual:@"fixture"]);
        assert(GSPhotosGetObject(nil, @"value") == nil);
        assert(GSPhotosGetObject([absent new], @"value") == nil);
        assert(GSPhotosGetObject([wrong new], @"value") == nil);

        // Mixed generations are selected per class; modern wins only with a valid ABI.
        class_addMethod(legacy,
                        sel_registerName("didCompleteWithSuccess:resultantMediaItem:error:"),
                        (IMP)Done, "v36@0:8B16@20@28");
        assert(GSPhotosCompletionForClass(legacy) == GSPhotosCompletionObject);
        class_addMethod(wrong,
                        sel_registerName("didCompleteWithSuccess:resultantMediaItem:errorCode:"),
                        (IMP)Done, "v36@0:8B16@20q28");
        assert(GSPhotosCompletionForClass(wrong) == GSPhotosCompletionCode);

        executable = @"OtherApp";
        assert(!GSPhotosHostSupported());
        NSLog(@"PASS zero-version-pinning host check, normalized ABI matching, Swift module "
              @"resolution and API-based completion selection");
    }
}
