#pragma once
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

// Zero version pinning: compatibility is determined solely by runtime class,
// selector, and normalized ABI verification so app updates remain supported.
static inline BOOL GSPhotosHostSupported(void) {
    return [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"]
        isEqual:@"GooglePhotos"];
}

static inline BOOL GSPhotosIsEncodingQualifierOrOffset(char c) {
    return (c >= '0' && c <= '9') || c == '+' || c == '-' || c == 'r' || c == 'n' || c == 'N' ||
           c == 'o' || c == 'O' || c == 'R' || c == 'V';
}

static inline void GSPhotosSkipBalanced(const char **cursor, char openChar, char closeChar) {
    const char *p = *cursor;
    if (*p != openChar)
        return;
    int depth = 0;
    while (*p) {
        if (*p == openChar)
            depth++;
        else if (*p == closeChar) {
            depth--;
            if (depth == 0) {
                p++;
                break;
            }
        }
        p++;
    }
    *cursor = p;
}

static inline BOOL GSPhotosNextEncodingToken(const char **cursor, char *outBuf, size_t cap,
                                             size_t *outLen) {
    const char *p = *cursor;
    while (*p && GSPhotosIsEncodingQualifierOrOffset(*p))
        p++;
    if (!*p) {
        *cursor = p;
        *outLen = 0;
        return NO;
    }
    size_t len = 0;
    while (*p == '^') {
        if (len + 1 >= cap)
            return NO;
        outBuf[len++] = *p++;
        while (*p && (*p == 'r' || *p == 'n' || *p == 'N' || *p == 'o' || *p == 'O' || *p == 'R' ||
                      *p == 'V'))
            p++;
    }
    if (*p == '@') {
        if (len + 2 >= cap)
            return NO;
        outBuf[len++] = '@';
        p++;
        if (*p == '?') {
            outBuf[len++] = '?';
            p++;
            if (*p == '<')
                GSPhotosSkipBalanced(&p, '<', '>');
        } else if (*p == '"') {
            p++;
            while (*p && *p != '"')
                p++;
            if (*p == '"')
                p++;
        }
    } else if (*p == '{' || *p == '(' || *p == '[') {
        char openChar = *p;
        char closeChar = openChar == '{' ? '}' : (openChar == '(' ? ')' : ']');
        const char *start = p;
        GSPhotosSkipBalanced(&p, openChar, closeChar);
        size_t span = (size_t)(p - start);
        if (len + span >= cap)
            return NO;
        memcpy(outBuf + len, start, span);
        len += span;
    } else {
        if (len + 1 >= cap)
            return NO;
        outBuf[len++] = *p++;
    }
    outBuf[len] = '\0';
    *outLen = len;
    *cursor = p;
    return YES;
}

// Compares canonical register/parameter ABI tokens while ignoring stack-frame
// offsets, qualifiers, renamed ObjC parameter classes (@"Foo"), and extended
// block payload annotations (@?<...>).
static inline BOOL GSPhotosEncodingMatches(const char *actual, const char *expected) {
    if (!actual || !expected)
        return NO;
    if (!strcmp(actual, expected))
        return YES;
    const char *pa = actual, *pe = expected;
    char ta[128], te[128];
    size_t la = 0, le = 0;
    while (YES) {
        BOOL ha = GSPhotosNextEncodingToken(&pa, ta, sizeof(ta), &la);
        BOOL he = GSPhotosNextEncodingToken(&pe, te, sizeof(te), &le);
        if (ha != he)
            return NO;
        if (!ha)
            return *pa == '\0' && *pe == '\0';
        if (la != le || memcmp(ta, te, la) != 0)
            return NO;
    }
}

static inline BOOL GSPhotosMethodMatches(Method method, const char *abi) {
    return method && GSPhotosEncodingMatches(method_getTypeEncoding(method), abi);
}

static inline BOOL GSPhotosHasMethod(Class cls, NSString *name, const char *abi) {
    if (!cls || !name)
        return NO;
    return GSPhotosMethodMatches(class_getInstanceMethod(cls, NSSelectorFromString(name)), abi);
}

static inline BOOL GSPhotosSwiftClassNameMatches(const char *mangled, const char *swiftName,
                                                 size_t swiftLen) {
    if (!mangled || !swiftName || !swiftLen || strncmp(mangled, "_TtC", 4) != 0)
        return NO;
    const char *p = mangled + 4;
    if (*p < '1' || *p > '9')
        return NO;
    size_t modLen = 0;
    while (*p >= '0' && *p <= '9') {
        modLen = modLen * 10 + (size_t)(*p - '0');
        if (modLen > 4096)
            return NO;
        p++;
    }
    for (size_t i = 0; i < modLen; i++) {
        if (!*p)
            return NO;
        p++;
    }
    if (*p == 'P') {
        p++;
        if (*p < '1' || *p > '9')
            return NO;
        size_t privLen = 0;
        while (*p >= '0' && *p <= '9') {
            privLen = privLen * 10 + (size_t)(*p - '0');
            if (privLen > 4096)
                return NO;
            p++;
        }
        for (size_t i = 0; i < privLen; i++) {
            if (!*p)
                return NO;
            p++;
        }
    }
    if (*p < '1' || *p > '9')
        return NO;
    size_t clsLen = 0;
    while (*p >= '0' && *p <= '9') {
        clsLen = clsLen * 10 + (size_t)(*p - '0');
        if (clsLen > 4096)
            return NO;
        p++;
    }
    return clsLen == swiftLen && strncmp(p, swiftName, swiftLen) == 0 && p[swiftLen] == '\0';
}

// Resolves an Objective-C class name directly, falling back to Swift mangled
// _TtC<modLen><Module>[P<privLen><Priv>]<clsLen><swiftName> lookup so internal
// Bazel target/directory moves across Google Photos updates do not break hooks.
static inline Class GSPhotosResolveClass(NSString *objcName, NSString *swiftName) {
    if (objcName.length) {
        Class direct = NSClassFromString(objcName);
        if (direct)
            return direct;
    }
    if (!swiftName.length)
        return Nil;
    Class directSwift = NSClassFromString(swiftName);
    if (directSwift)
        return directSwift;
    const char *target = swiftName.UTF8String;
    if (!target || !*target)
        return Nil;
    size_t targetLen = strlen(target);
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    if (!classes)
        return Nil;
    Class matched = Nil;
    for (unsigned int i = 0; i < count; i++) {
        const char *raw = class_getName(classes[i]);
        if (GSPhotosSwiftClassNameMatches(raw, target, targetLen)) {
            matched = classes[i];
            break;
        }
    }
    free(classes);
    return matched;
}

typedef NS_ENUM(NSUInteger, GSPhotosCompletionAPI) {
    GSPhotosCompletionUnavailable = 0,
    GSPhotosCompletionObject,
    GSPhotosCompletionCode
};
static inline GSPhotosCompletionAPI GSPhotosCompletionForClass(Class cls) {
    if (GSPhotosHasMethod(cls, @"didCompleteWithSuccess:resultantMediaItem:error:", "v@:B@@"))
        return GSPhotosCompletionObject;
    if (GSPhotosHasMethod(cls, @"didCompleteWithSuccess:resultantMediaItem:errorCode:", "v@:B@q"))
        return GSPhotosCompletionCode;
    return GSPhotosCompletionUnavailable;
}
static inline NSString *GSPhotosAssetCompletion(Class cls) {
    switch (GSPhotosCompletionForClass(cls)) {
    case GSPhotosCompletionObject:
        return @"didCompleteWithSuccess:resultantMediaItem:error:";
    case GSPhotosCompletionCode:
        return @"didCompleteWithSuccess:resultantMediaItem:errorCode:";
    default:
        return nil;
    }
}
static inline const char *GSPhotosAssetCompletionABI(Class cls) {
    return GSPhotosCompletionForClass(cls) == GSPhotosCompletionCode ? "v@:B@q" : "v@:B@@";
}
