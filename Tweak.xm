// AndroidBack — Android-style back gesture (both edges) for iOS 15-17
//
// Логика "Назад" как в Android:
//   1. Если открыта клавиатура            -> скрыть клавиатуру
//   2. Если в приложении есть WKWebView   -> history back (если есть куда)
//   3. Если есть UINavigationController   -> pop
//   4. Если открыт модальный экран/алерт  -> dismiss
//   5. Иначе                              -> выход на домашний экран
//
// Анимация: "пузырь" со стрелкой выезжает от края и следует за пальцем
// (по X — вытягивается, по Y — едет вслед за пальцем).

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

#define AB_HOME_NOTIFY "com.androidback.gohome"

static const CGFloat kTrigger  = 80.0;   // сколько тянуть пальцем, чтобы сработало
static const CGFloat kMaxDepth = 52.0;   // максимальный вылет пузыря
static BOOL gKeyboardVisible = NO;
static BOOL gIsSpringBoard   = NO;
static const void *kAttachedKey = &kAttachedKey;

#pragma mark - Выход на домашний экран (выполняется в SpringBoard)

static void ABGoHome(void) {
    UIApplication *app = [UIApplication sharedApplication];

    SEL s1 = NSSelectorFromString(@"_simulateHomeButtonPress");
    if ([app respondsToSelector:s1]) {
        ((void (*)(id, SEL))objc_msgSend)(app, s1);
        return;
    }

    Class uiCtl = NSClassFromString(@"SBUIController");
    SEL shared = NSSelectorFromString(@"sharedInstance");
    if (uiCtl && [uiCtl respondsToSelector:shared]) {
        id ctl = ((id (*)(id, SEL))objc_msgSend)(uiCtl, shared);
        SEL s2 = NSSelectorFromString(@"clickedMenuButton");
        if ([ctl respondsToSelector:s2]) {
            ((void (*)(id, SEL))objc_msgSend)(ctl, s2);
            return;
        }
    }
    NSLog(@"[AndroidBack] не найден селектор для выхода на домашний экран");
}

#pragma mark - Помощники для поиска текущего экрана

static UIViewController *ABTop(UIViewController *vc) {
    for (int i = 0; i < 30 && vc; i++) {
        UIViewController *next = nil;
        if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            next = vc.presentedViewController;
        } else if ([vc isKindOfClass:[UINavigationController class]]) {
            next = ((UINavigationController *)vc).topViewController;
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            next = ((UITabBarController *)vc).selectedViewController;
        } else if ([vc isKindOfClass:[UISplitViewController class]]) {
            next = ((UISplitViewController *)vc).viewControllers.lastObject;
        }
        if (!next || next == vc) break;
        vc = next;
    }
    return vc;
}

static WKWebView *ABFindWeb(UIView *v, UIWindow *win) {
    if ([v isKindOfClass:[WKWebView class]] && !v.hidden && v.alpha > 0.01 && v.window) {
        CGRect r = CGRectIntersection([v convertRect:v.bounds toView:win], win.bounds);
        if (r.size.width * r.size.height > win.bounds.size.width * win.bounds.size.height * 0.4) {
            return (WKWebView *)v;
        }
    }
    for (UIView *s in [v.subviews reverseObjectEnumerator]) {
        WKWebView *w = ABFindWeb(s, win);
        if (w) return w;
    }
    return nil;
}

#pragma mark - Действие "Назад"

static void ABPerformBack(UIWindow *win) {
    // 1. Клавиатура
    if (gKeyboardVisible) {
        [win endEditing:YES];
        return;
    }

    UIViewController *top = ABTop(win.rootViewController);
    if (!top) {
        notify_post(AB_HOME_NOTIFY);
        return;
    }

    // 2. WebView
    WKWebView *wv = ABFindWeb(top.view, win);
    if (wv && wv.canGoBack) {
        [wv goBack];
        return;
    }

    // 3. Navigation stack
    for (UIViewController *c = top; c; c = c.parentViewController) {
        if ([c isKindOfClass:[UINavigationController class]]) {
            UINavigationController *n = (UINavigationController *)c;
            if (n.viewControllers.count > 1) {
                [n popViewControllerAnimated:YES];
                return;
            }
        }
    }

    // 4. Модальный экран / алерт
    UIViewController *presenter = top.presentingViewController;
    if (presenter) {
        for (UIViewController *c = top; c; c = c.parentViewController) {
            if (c.isModalInPresentation) return;   // экран нельзя закрывать (как non-cancelable dialog)
        }
        [presenter dismissViewControllerAnimated:YES completion:nil];
        return;
    }

    // 5. Выход на домашний экран
    notify_post(AB_HOME_NOTIFY);
}

#pragma mark - Форма "пузыря"

static UIBezierPath *ABPath(BOOL left, CGFloat W, CGFloat y, CGFloat depth) {
    CGFloat h = 44.0 + depth * 0.6;
    CGFloat k = 0.5;
#define X(v) (left ? (v) : (W - (v)))
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(X(0), y - h)];
    [p addCurveToPoint:CGPointMake(X(depth), y)
         controlPoint1:CGPointMake(X(0),     y - h * k)
         controlPoint2:CGPointMake(X(depth), y - h * k)];
    [p addCurveToPoint:CGPointMake(X(0), y + h)
         controlPoint1:CGPointMake(X(depth), y + h * k)
         controlPoint2:CGPointMake(X(0),     y + h * k)];
    [p closePath];
#undef X
    return p;
}

#pragma mark - Обработчик жеста

@interface ABHandler : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *overlay;
@property (nonatomic, strong) CAShapeLayer *bump;
@property (nonatomic, strong) UIImageView *arrow;
@property (nonatomic, strong) UIImpactFeedbackGenerator *haptic;
@property (nonatomic, assign) BOOL left;
@property (nonatomic, assign) BOOL reached;
+ (instancetype)shared;
- (void)handlePan:(UIScreenEdgePanGestureRecognizer *)g;
@end

@implementation ABHandler

+ (instancetype)shared {
    static ABHandler *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [ABHandler new]; });
    return h;
}

- (void)beginInWindow:(UIWindow *)win left:(BOOL)left {
    [self.overlay removeFromSuperview];
    self.left = left;
    self.reached = NO;

    BOOL dark = win.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    UIColor *bg = dark ? [UIColor colorWithWhite:0.92 alpha:0.94] : [UIColor colorWithWhite:0.12 alpha:0.94];
    UIColor *fg = dark ? [UIColor blackColor] : [UIColor whiteColor];

    UIView *o = [[UIView alloc] initWithFrame:win.bounds];
    o.userInteractionEnabled = NO;
    o.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    CAShapeLayer *s = [CAShapeLayer layer];
    s.frame = o.bounds;
    s.fillColor = bg.CGColor;
    s.shadowColor = [UIColor blackColor].CGColor;
    s.shadowOpacity = 0.25;
    s.shadowRadius = 6;
    s.shadowOffset = CGSizeMake(0, 2);
    [o.layer addSublayer:s];

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:(left ? @"chevron.left" : @"chevron.right") withConfiguration:cfg];
    UIImageView *arrow = [[UIImageView alloc] initWithImage:img];
    arrow.tintColor = fg;
    arrow.alpha = 0;
    [o addSubview:arrow];

    [win addSubview:o];
    [win bringSubviewToFront:o];

    self.overlay = o;
    self.bump = s;
    self.arrow = arrow;
    self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [self.haptic prepare];
}

- (void)updateDist:(CGFloat)dist y:(CGFloat)y {
    if (!self.overlay) return;
    CGFloat W = self.overlay.bounds.size.width;
    CGFloat H = self.overlay.bounds.size.height;
    y = MAX(60, MIN(H - 60, y));

    CGFloat depth = MIN(kMaxDepth, dist * 0.6);
    CGFloat p = MIN(1.0, dist / kTrigger);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.bump.path = ABPath(self.left, W, y, depth).CGPath;
    [CATransaction commit];

    CGFloat ax = self.left ? depth * 0.5 : W - depth * 0.5;
    self.arrow.center = CGPointMake(ax, y);
    self.arrow.alpha = MIN(1.0, depth / 26.0);
    CGFloat sc = 0.6 + 0.4 * p;
    self.arrow.transform = CGAffineTransformMakeScale(sc, sc);

    if (p >= 1.0 && !self.reached) {
        self.reached = YES;
        [self.haptic impactOccurred];
    } else if (p < 0.85) {
        self.reached = NO;
    }
}

- (void)finish:(BOOL)fire {
    UIView *o = self.overlay;
    CAShapeLayer *s = self.bump;
    UIImageView *arrow = self.arrow;
    BOOL left = self.left;
    if (!o) return;
    self.overlay = nil; self.bump = nil; self.arrow = nil;

    CGFloat W = o.bounds.size.width;
    CGFloat y = arrow.center.y;
    UIBezierPath *end = ABPath(left, W, y, 0);

    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"path"];
    a.fromValue = (__bridge id)s.path;
    a.toValue = (__bridge id)end.CGPath;
    a.duration = fire ? 0.18 : 0.26;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    s.path = end.CGPath;
    [s addAnimation:a forKey:@"retract"];

    [UIView animateWithDuration:(fire ? 0.18 : 0.22) animations:^{
        arrow.alpha = 0;
        CGFloat k = fire ? 1.3 : 0.5;
        arrow.transform = CGAffineTransformMakeScale(k, k);
    } completion:^(BOOL f) {
        [o removeFromSuperview];
    }];
}

- (void)handlePan:(UIScreenEdgePanGestureRecognizer *)g {
    UIWindow *win = (UIWindow *)g.view;
    BOOL left = (g.edges & UIRectEdgeLeft) != 0;
    CGPoint t = [g translationInView:win];
    CGFloat dist = left ? MAX(0, t.x) : MAX(0, -t.x);
    CGFloat y = [g locationInView:win].y;

    UIGestureRecognizerState st = g.state;

    if (st == UIGestureRecognizerStateBegan) {
        [self beginInWindow:win left:left];
    }
    if (st == UIGestureRecognizerStateBegan || st == UIGestureRecognizerStateChanged) {
        [self updateDist:dist y:y];
    } else if (st == UIGestureRecognizerStateEnded) {
        CGFloat vx = [g velocityInView:win].x;
        CGFloat v = left ? vx : -vx;
        BOOL fire = (dist >= kTrigger) || (dist > 28 && v > 900);   // протяжка или быстрый флик
        [self finish:fire];
        if (fire) ABPerformBack(win);
    } else if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        [self finish:NO];
    }
}

#pragma mark UIGestureRecognizerDelegate

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    return g.view.window != nil || [g.view isKindOfClass:[UIWindow class]];
}

// Наш жест имеет приоритет над системными/приложенческими edge-жестами
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return [other isKindOfClass:[UIScreenEdgePanGestureRecognizer class]] && other.delegate != self;
}

@end

#pragma mark - Подключение жеста к окну

static void ABAttach(UIWindow *w) {
    if (!w || objc_getAssociatedObject(w, kAttachedKey)) return;
    if (w.windowLevel != UIWindowLevelNormal) return;

    NSString *cn = NSStringFromClass([w class]);
    if ([cn containsString:@"Keyboard"] || [cn containsString:@"TextEffects"] ||
        [cn containsString:@"Remote"]   || [cn containsString:@"Overlay"]) return;

    ABHandler *h = [ABHandler shared];
    for (NSNumber *e in @[@(UIRectEdgeLeft), @(UIRectEdgeRight)]) {
        UIScreenEdgePanGestureRecognizer *g =
            [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:h action:@selector(handlePan:)];
        g.edges = (UIRectEdge)e.unsignedIntegerValue;
        g.delegate = h;
        g.cancelsTouchesInView = YES;
        g.delaysTouchesBegan = NO;
        [w addGestureRecognizer:g];
    }
    objc_setAssociatedObject(w, kAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Хуки

%group App
%hook UIWindow
- (void)becomeKeyWindow {
    %orig;
    ABAttach(self);
}
- (void)makeKeyAndVisible {
    %orig;
    ABAttach(self);
}
%end
%end

%group SB
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    static int token;
    notify_register_dispatch(AB_HOME_NOTIFY, &token, dispatch_get_main_queue(), ^(int t) {
        ABGoHome();
    });
}
%end
%end

%ctor {
    @autoreleasepool {
        NSString *proc = [[NSProcessInfo processInfo] processName];
        if ([proc isEqualToString:@"SpringBoard"]) {
            gIsSpringBoard = YES;
            %init(SB);
            return;
        }

        // Только настоящие приложения (.app), без расширений (.appex) и демонов
        NSString *path = [[NSBundle mainBundle] bundlePath];
        if (![path hasSuffix:@".app"]) return;

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIKeyboardWillShowNotification object:nil queue:nil
                    usingBlock:^(NSNotification *n) { gKeyboardVisible = YES; }];
        [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:nil
                    usingBlock:^(NSNotification *n) { gKeyboardVisible = NO; }];

        %init(App);
    }
}
