#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static char automaticStyleKey;

// The style factories return distinct objects, even for two requests for
// .automatic. Mark those objects without changing what the factory returns.
API_AVAILABLE(ios(26.0))
static void LCMarkAutomaticWindowingStyles(void) {
    SEL selector = @selector(automaticStyle);
    Method factory = class_getClassMethod(UISceneWindowingControlStyle.class, selector);
    id (*original)(Class, SEL) = (void *)method_getImplementation(factory);
    method_setImplementation(factory, imp_implementationWithBlock(^id(Class cls) {
        id style = original(cls, selector);
        objc_setAssociatedObject(style, &automaticStyleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return style;
    }));
}

// Override only the concrete delegate class, never its shared superclass.
API_AVAILABLE(ios(26.0))
static void LCInstallWindowingControlStyle(id<UISceneDelegate> delegate) {
    static char installedKey;
    Class cls = object_getClass(delegate);
    if (![delegate conformsToProtocol:@protocol(UISceneDelegate)] ||
        objc_getAssociatedObject(cls, &installedKey)) return;

    SEL selector = @selector(preferredWindowingControlStyleForScene:);
    Method method = class_getInstanceMethod(cls, selector);
    // A delegate proxy may already forward this optional method to the app.
    if (!method && [delegate respondsToSelector:selector]) return;

    typedef UISceneWindowingControlStyle *(*StyleIMP)(id, SEL, UIWindowScene *);
    StyleIMP original = method ? (StyleIMP)method_getImplementation(method) : NULL;
    IMP replacement = imp_implementationWithBlock(^UISceneWindowingControlStyle *(id receiver, UIWindowScene *scene) {
        UISceneWindowingControlStyle *style = original ? original(receiver, selector, scene) : nil;
        if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
            return original ? style : UISceneWindowingControlStyle.automaticStyle;
        }
        if (!original || (style && objc_getAssociatedObject(style, &automaticStyleKey))) {
            return UISceneWindowingControlStyle.minimalStyle;
        }
        return style;
    });
    const char *types = protocol_getMethodDescription(@protocol(UIWindowSceneDelegate), selector, NO, YES).types;
    class_replaceMethod(cls, selector, replacement, types);
    objc_setAssociatedObject(cls, &installedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LCWindowingControlHooksInit(void) {
    if (@available(iOS 26.0, *)) {
        if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad ||
            NSProcessInfo.processInfo.isiOSAppOnMac) return;

        static dispatch_once_t once;
        dispatch_once(&once, ^{
            LCMarkAutomaticWindowingStyles();
            [NSNotificationCenter.defaultCenter addObserverForName:UISceneWillConnectNotification
                                                            object:nil queue:nil usingBlock:^(NSNotification *note) {
                UIScene *scene = note.object;
                if ([scene isKindOfClass:UIWindowScene.class] &&
                    [scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
                    LCInstallWindowingControlStyle(scene.delegate);
                }
            }];
        });
    }
}
