#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "LCDebugLog.h"
#import "../utils.h"
#import "Tweaks.h"

static char kLCFullscreenBackGestureKey;
static char kLCFullscreenBackDelegateKey;

@interface LCFullscreenBackPanGestureRecognizer : UIPanGestureRecognizer
@end

@implementation LCFullscreenBackPanGestureRecognizer
@end

static id LCInternalInteractivePopTarget(UIGestureRecognizer *edgeGesture, SEL expectedAction) {
    if (!edgeGesture || !expectedAction) return nil;
    Ivar targetsIvar = class_getInstanceVariable(UIGestureRecognizer.class, "_targets");
    if (!targetsIvar) return nil;
    id targetsObj = object_getIvar(edgeGesture, targetsIvar);
    if (![targetsObj isKindOfClass:NSArray.class]) return nil;
    for (id entry in (NSArray *)targetsObj) {
        Ivar targetIvar = class_getInstanceVariable(object_getClass(entry), "_target");
        if (!targetIvar) continue;
        id target = object_getIvar(entry, targetIvar);
        if (target && [target respondsToSelector:expectedAction]) {
            return target;
        }
    }
    return nil;
}

static BOOL LCNavigationControllerIsTransitioning(UINavigationController *nav) {
    if (nav.transitionCoordinator != nil) return YES;
    SEL sel = NSSelectorFromString(@"_isTransitioning");
    if ([nav respondsToSelector:sel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(nav, sel);
    }
    return NO;
}

static BOOL LCScrollViewCanScrollBackward(UIScrollView *scrollView, BOOL isRTL) {
    if (!scrollView.isScrollEnabled) return NO;
    if (scrollView.contentSize.width <= scrollView.bounds.size.width + 1.0) return NO;
    UIEdgeInsets insets = scrollView.adjustedContentInset;
    if (isRTL) {
        return scrollView.contentOffset.x < scrollView.contentSize.width - scrollView.bounds.size.width + insets.right - 1.0;
    }
    return scrollView.contentOffset.x > -insets.left + 1.0;
}

static BOOL LCTouchViewHasScrollableAncestor(UIView *touchView, UIView *stopView, BOOL isRTL) {
    for (UIView *view = touchView; view && view != stopView; view = view.superview) {
        if ([view isKindOfClass:UIScrollView.class] &&
            LCScrollViewCanScrollBackward((UIScrollView *)view, isRTL)) {
            return YES;
        }
    }
    return NO;
}

static BOOL LCViewIsExcludedControl(UIView *touchView, UIView *stopView) {
    Class mapViewClass = objc_lookUpClass("MKMapView");
    Class canvasViewClass = objc_lookUpClass("PKCanvasView");
    for (UIView *view = touchView; view && view != stopView; view = view.superview) {
        if ([view isKindOfClass:UISlider.class] ||
            [view isKindOfClass:UISwitch.class] ||
            [view isKindOfClass:UISegmentedControl.class] ||
            [view isKindOfClass:UIPageControl.class] ||
            (mapViewClass && [view isKindOfClass:mapViewClass]) ||
            (canvasViewClass && [view isKindOfClass:canvasViewClass])) {
            return YES;
        }
    }
    return NO;
}

@interface LCFullscreenBackGestureDelegate : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UINavigationController *navigationController;
@property (nonatomic, weak) UIView *lastTouchView;
@end

@implementation LCFullscreenBackGestureDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UINavigationController *nav = self.navigationController;
    if (!nav || nav.viewControllers.count <= 1) return NO;
    if (LCViewIsExcludedControl(touch.view, nav.view)) return NO;
    self.lastTouchView = touch.view;
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    UINavigationController *nav = self.navigationController;
    if (!nav || !nav.view.window || nav.viewControllers.count <= 1 ||
        nav.presentedViewController != nil || LCNavigationControllerIsTransitioning(nav)) {
        return NO;
    }
    if (![gestureRecognizer isKindOfClass:UIPanGestureRecognizer.class]) return NO;
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
    BOOL isRTL = (nav.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft);
    CGPoint translation = [pan translationInView:pan.view];
    CGPoint velocity = [pan velocityInView:pan.view];
    CGFloat dx = isRTL ? -translation.x : translation.x;
    CGFloat vx = isRTL ? -velocity.x : velocity.x;
    if (!(vx > 0 && dx >= 0 && fabs(vx) > fabs(velocity.y) * 1.2 && fabs(dx) >= fabs(translation.y) * 0.8)) {
        return NO;
    }
    if (LCTouchViewHasScrollableAncestor(self.lastTouchView, nav.view, isRTL)) {
        return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    UINavigationController *nav = self.navigationController;
    if (!nav || !otherGestureRecognizer || otherGestureRecognizer == gestureRecognizer) return NO;
    if (otherGestureRecognizer == nav.interactivePopGestureRecognizer) {
        return YES;
    }
    if (@available(iOS 26.0, *)) {
        if (otherGestureRecognizer == nav.interactiveContentPopGestureRecognizer) {
            return YES;
        }
    }
    if ([otherGestureRecognizer isKindOfClass:LCFullscreenBackPanGestureRecognizer.class] &&
        otherGestureRecognizer.view != nav.view &&
        [otherGestureRecognizer.view isDescendantOfView:nav.view]) {
        return YES;
    }
    if (otherGestureRecognizer.view == nav.view &&
        [otherGestureRecognizer isKindOfClass:UIPanGestureRecognizer.class]) {
        return YES;
    }
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    UINavigationController *nav = self.navigationController;
    if (!nav || ![otherGestureRecognizer.view isKindOfClass:UIScrollView.class]) return NO;
    UIScrollView *sv = (UIScrollView *)otherGestureRecognizer.view;
    if (otherGestureRecognizer == sv.panGestureRecognizer && [sv isDescendantOfView:nav.view]) {
        BOOL isRTL = (nav.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft);
        return !LCScrollViewCanScrollBackward(sv, isRTL);
    }
    return NO;
}

@end

static void LCInstallFullscreenBackGestureIfNeeded(UINavigationController *nav) {
    if (!nav) return;
    UIGestureRecognizer *edgeGesture = nav.interactivePopGestureRecognizer;
    UIView *hostView = edgeGesture.view;
    if (!edgeGesture || !hostView) return;

    UIGestureRecognizer *existing = objc_getAssociatedObject(nav, &kLCFullscreenBackGestureKey);
    if (existing && [hostView.gestureRecognizers containsObject:existing]) {
        return;
    }

    SEL action = NSSelectorFromString(@"handleNavigationTransition:");
    id target = LCInternalInteractivePopTarget(edgeGesture, action);
    if (!target) {
        static dispatch_once_t missingOnce;
        dispatch_once(&missingOnce, ^{
            LCLaunchLog(@"FullscreenBack", @"interactive pop target unavailable");
        });
        return;
    }

    LCFullscreenBackPanGestureRecognizer *pan = [[LCFullscreenBackPanGestureRecognizer alloc] initWithTarget:target action:action];
    pan.maximumNumberOfTouches = 1;
    LCFullscreenBackGestureDelegate *delegate = [LCFullscreenBackGestureDelegate new];
    delegate.navigationController = nav;
    pan.delegate = delegate;

    objc_setAssociatedObject(nav, &kLCFullscreenBackGestureKey, pan, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(nav, &kLCFullscreenBackDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [hostView addGestureRecognizer:pan];
}

static void (*orig_nav_viewDidLoad)(id, SEL);
static void (*orig_nav_pushViewController)(id, SEL, UIViewController *, BOOL);
static void (*orig_nav_setViewControllers)(id, SEL, NSArray<UIViewController *> *, BOOL);

static void lc_fb_viewDidLoad(UINavigationController *self, SEL _cmd) {
    if (orig_nav_viewDidLoad) orig_nav_viewDidLoad(self, _cmd);
    LCInstallFullscreenBackGestureIfNeeded(self);
}

static void lc_fb_pushViewController(UINavigationController *self, SEL _cmd, UIViewController *viewController, BOOL animated) {
    if (orig_nav_pushViewController) orig_nav_pushViewController(self, _cmd, viewController, animated);
    LCInstallFullscreenBackGestureIfNeeded(self);
}

static void lc_fb_setViewControllers(UINavigationController *self, SEL _cmd, NSArray<UIViewController *> *viewControllers, BOOL animated) {
    if (orig_nav_setViewControllers) orig_nav_setViewControllers(self, _cmd, viewControllers, animated);
    LCInstallFullscreenBackGestureIfNeeded(self);
}

// Install directly on UINavigationController without mutating inherited UIViewController methods.
static void LCInstallNavHook(Class cls, SEL selector, IMP replacement, IMP *origOut) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return;
    const char *types = method_getTypeEncoding(method);
    IMP previous = method_getImplementation(method);
    if (!class_addMethod(cls, selector, replacement, types)) {
        previous = method_setImplementation(method, replacement);
    }
    if (origOut) *origOut = previous;
}

void LCFullscreenBackGestureHooksInit(void) {
    if (!NSUserDefaults.lcGuestAppId || NSUserDefaults.isSideStore ||
        ![NSUserDefaults.guestAppInfo[@"LCFullscreenBackGesture"] boolValue]) {
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class navClass = UINavigationController.class;
        LCInstallNavHook(navClass, @selector(viewDidLoad), (IMP)lc_fb_viewDidLoad, (IMP *)&orig_nav_viewDidLoad);
        LCInstallNavHook(navClass, @selector(pushViewController:animated:), (IMP)lc_fb_pushViewController, (IMP *)&orig_nav_pushViewController);
        LCInstallNavHook(navClass, @selector(setViewControllers:animated:), (IMP)lc_fb_setViewControllers, (IMP *)&orig_nav_setViewControllers);
        LCLaunchLog(@"FullscreenBack", @"hooks installed");
    });
}
