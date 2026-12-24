#import "../Shared/GSPhotosCompatibility.h"
#import "../Shared/GSLocalization.h"
#import "GSAccountMenu.h"
#import "GSPanel.h"
#import "../Native/GSNativeAccount.h"
#import "../Native/GSUnlimitedStorage.h"
#import <objc/runtime.h>
#import <objc/message.h>

// Private declarations are version/ABI checked before any hook is installed.
@interface NSObject (GSMenuItemConstruction)
- (instancetype)initWithTitle:(NSString *)title icon:(UIImage *)icon itemType:(NSInteger)type;
@end
static char GSMenuMarker;
static void (*GSUIAction)(id, SEL, NSInteger, id, id);
static NSUInteger (*GSSections)(id, SEL, id);
static NSUInteger (*GSItems)(id, SEL, id, NSUInteger);
static id (*GSItem)(id, SEL, id, NSIndexPath *);
static void (*GSAction)(id, SEL, id, NSIndexPath *);
static NSUInteger GSSection(id object, id controller) {
    return GSSections(object,
                      NSSelectorFromString(@"numberOfCustomSectionsForAccountMenuViewController:"),
                      controller);
}
static NSUInteger GSMenuSections(id object, SEL selector, id controller) {
    return GSSections(object, selector, controller) + 1;
}
static NSUInteger GSMenuItems(id object, SEL selector, id controller, NSUInteger section) {
    return section == GSSection(object, controller)
               ? 1
               : GSItems(object, selector, controller, section);
}
static BOOL GSOwnItem(id object, id controller, NSIndexPath *path) {
    return path.section == GSSection(object, controller) && path.row == 0;
}
static id GSMenuItem(id object, SEL selector, id controller, NSIndexPath *path) {
    if (!GSOwnItem(object, controller, path))
        return GSItem(object, selector, controller, path);
    // itemType 1 is the native custom-action row, verified at 0x100c0ca10.
    Class itemClass =
        GSPhotosResolveClass(@"OGLAccountMenuCustomItem", @"OGLAccountMenuCustomItem");
    id item = [[itemClass alloc] initWithTitle:GSL(@"GoToHP settings")
                                          icon:[UIImage systemImageNamed:@"gearshape"]
                                      itemType:1];
    objc_setAssociatedObject(item, &GSMenuMarker, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return item;
}
static void GSMenuAction(id object, SEL selector, id controller, NSIndexPath *path) {
    if (!GSOwnItem(object, controller, path)) {
        GSAction(object, selector, controller, path);
        return;
    }
    GSPresentSettings([controller isKindOfClass:UIViewController.class] ? controller : nil);
}
static id GSMenuGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (!GSPhotosMethodMatches(method, "@@:"))
        return nil;
    return ((id(*)(id, SEL))objc_msgSend)(object, selector);
}
static void GSMenuUIAction(id object, SEL selector, NSInteger type, id path, id controller) {
    // The native implementation dismisses the menu BEFORE invoking its delegate.
    // Identify our item through this session's data source, not a global row number.
    id item = nil;
    @try {
        id session = GSMenuGet(object, @"session");
        id presenter = GSMenuGet(session, @"accountMenuPresenter");
        id deps = GSMenuGet(presenter, @"accountMenuDependencies");
        id source = GSMenuGet(deps, @"customItemsDataSource");
        SEL itemSelector =
            NSSelectorFromString(@"accountMenuViewController:customItemAtIndexPath:");
        Method method = class_getInstanceMethod(object_getClass(source), itemSelector);
        if ([path isKindOfClass:NSIndexPath.class] && GSPhotosMethodMatches(method, "@@:@@"))
            item = ((id(*)(id, SEL, id, id))objc_msgSend)(source, itemSelector, controller, path);
    } @catch (NSException *exception) {
        item = nil;
    }
    if ([objc_getAssociatedObject(item, &GSMenuMarker) boolValue]) {
        GSPresentSettings([controller isKindOfClass:UIViewController.class] ? controller : nil);
        return;
    }
    GSUIAction(object, selector, type, path, controller);
}
void GSInstallAccountMenu(void) {
    GSInstallUnlimitedStorage();
    static BOOL installed;
    if (installed ||
        ![[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"]
            isEqual:@"GooglePhotos"] ||
        !GSPhotosHostSupported())
        return;
    Class cls = GSPhotosResolveClass(@"PHSMyAccountMenuDataSource", @"PHSMyAccountMenuDataSource");
    NSArray *selectors = @[
        @"numberOfCustomSectionsForAccountMenuViewController:",
        @"accountMenuViewController:numberOfCustomItemsInSectionAtIndex:",
        @"accountMenuViewController:customItemAtIndexPath:",
        @"accountMenuViewController:performActionAtIndexPath:"
    ];
    const char *encodings[] = {"Q@:@", "Q@:@Q", "@@:@@", "v@:@@"};
    Method methods[4];
    for (NSUInteger i = 0; i < 4; i++) {
        methods[i] = class_getInstanceMethod(cls, NSSelectorFromString(selectors[i]));
        if (!GSPhotosMethodMatches(methods[i], encodings[i]))
            return;
    }
    Class itemClass =
        GSPhotosResolveClass(@"OGLAccountMenuCustomItem", @"OGLAccountMenuCustomItem");
    Method init = class_getInstanceMethod(itemClass, @selector(initWithTitle:icon:itemType:));
    if (!GSPhotosMethodMatches(init, "@@:@@q"))
        return;
    GSSections = (void *)method_setImplementation(methods[0], (IMP)GSMenuSections);
    GSItems = (void *)method_setImplementation(methods[1], (IMP)GSMenuItems);
    GSItem = (void *)method_setImplementation(methods[2], (IMP)GSMenuItem);
    GSAction = (void *)method_setImplementation(methods[3], (IMP)GSMenuAction);
    // Optional pre-dismiss hook; the delegate remains a fallback for other routes.
    Class handler =
        GSPhotosResolveClass(@"OGLAccountMenuUIEventHandler", @"OGLAccountMenuUIEventHandler");
    Method action = class_getInstanceMethod(
        handler,
        NSSelectorFromString(@"performCustomActionType:indexPath:accountMenuViewController:"));
    if (GSPhotosMethodMatches(action, "v@:q@@"))
        GSUIAction = (void *)method_setImplementation(action, (IMP)GSMenuUIAction);
    installed = YES;
    GSInstallNativeAccount();
}
