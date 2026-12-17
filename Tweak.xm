// AndroidBack 1.1 — Android-style back gesture (both edges) for iOS 15-17
//
// Логика "Назад":
//   1. клавиатура открыта            -> скрыть клавиатуру
//   2. активен UISearchController    -> закрыть поиск
//   3. WKWebView с историей          -> history back
//   4. UINavigationController > 1    -> pop
//   5. модальный экран / алерт       -> dismiss
//   6. иначе                         -> выход на домашний экран (настраивается)

#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

#define AB_DOMAIN       "com.androidback.tweak"
#define AB_PREFS_NOTIFY "com.androidback.tweak/ReloadPrefs"
#define AB_HOME_NOTIFY  "com.androidback.gohome"
#define AB_LOG_PATH     @"/var/tmp/AndroidBack.log"

static const CGFloat kMaxDepth = 52.0;
static BOOL gKeyboardVisible = NO;
static BOOL gIsSpringBoard   = NO;
static BOOL gAppExcluded     = NO;
static const void *kAttachedKey = &kAttachedKey;

#pragma mark - Настройки

typedef struct {
    BOOL enabled, left, right, fling, haptics, animation, exclusive, debug;
    CGFloat edge, trigger;
    int rootAction;   // 0 = домой, 1 = ничего
    int homeMethod;   // 0 = авто, 1 = _simulateHomeButtonPress, 2 = clickedMenuButton, 3 = handleHomeButtonSinglePressUp
} ABPrefs;

static ABPrefs gP = { YES, YES, YES, YES, YES, YES, YES, NO, 28.0, 80.0, 0, 0 };

static id ABGet(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR(AB_DOMAIN));
    return v ? CFBridgingRelease(v) : nil;
}
static BOOL ABBool(NSString *k, BOOL d) {
    id v = ABGet(k);
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : d;
}
static double ABNum(NSString *k, double d) {
    id v = ABGet(k);
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : d;
}

static void ABLoadPrefs(void) {
    CFPreferencesAppSynchronize(CFSTR(AB_DOMAIN));
    gP.enabled   = ABBool(@"enabled", YES);
    gP.left      = ABBool(@"leftEdge", YES);
    gP.right     = ABBool(@"rightEdge", YES);
    gP.fling     = ABBool(@"fling", YES);
    gP.haptics   = ABBool(@"haptics", YES);
    gP.animation = ABBool(@"animation", YES);
    gP.debug     = ABBool(@"debug", NO);
    gP.exclusive = ((int)ABNum(@"mode", 0) == 0);
    gP.edge      = MAX(10.0, MIN(60.0, ABNum(@"edgeWidth", 28.0)));
    gP.trigger   = MAX(40.0, MIN(160.0, ABNum(@"trigger", 80.0)));
    gP.rootAction = (int)ABNum(@"rootAction", 0);
    gP.homeMethod = (int)ABNum(@"homeMethod", 0);

    gAppExcluded = NO;
    NSString *ex = ABGet(@"excluded");
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if ([ex isKindOfClass:[NSString class]] && bid.length) {
        NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@", \n\t;"];
        for (NSString *s in [ex componentsSeparatedByCharactersInSet:sep]) {
            if (s.length && [s caseInsensitiveCompare:bid] == NSOrderedSame) { gAppExcluded = YES; break; }
        }
    }
}

static void ABRegisterPrefsNotify(void) {
    static int tok;
    notify_register_dispatch(AB_PREFS_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) {
        ABLoadPrefs();
    });
}

#pragma mark - Лог (только SpringBoard, включается в настройках)

static void ABLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void ABLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[AndroidBack] %@", s);
    if (gIsSpringBoard && gP.debug) {
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], s];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:AB_LOG_PATH];
        if (!fh) {
            [line writeToFile:AB_LOG_PATH atomically:NO encoding:NSUTF8StringEncoding error:nil];
        } else {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    }
}

#pragma mark - Выход на домашний экран (выполняется в SpringBoard)

static id ABShared(NSString *cn, NSString *sel) {
    Class c = NSClassFromString(cn);
    SEL s = NSSelectorFromString(sel);
    if (c && [c respondsToSelector:s]) return ((id (*)(id, SEL))objc_msgSend)(c, s);
    return nil;
}

static BOOL ABTrySel(id target, NSString *selName) {
    SEL s = NSSelectorFromString(selName);
    if (target && [target respondsToSelector:s]) {
        ABLog(@"вызов -[%@ %@]", NSStringFromClass([target class]), selName);
        ((void (*)(id, SEL))objc_msgSend)(target, s);
        return YES;
    }
    ABLog(@"нет селектора %@ у %@", selName, target ? NSStringFromClass([target class]) : @"(nil)");
    return NO;
}

static void ABDumpClass(NSString *cn) {
    Class c = NSClassFromString(cn);
    if (!c) { ABLog(@"[dump] класса %@ нет", cn); return; }
    unsigned n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        NSString *l = [name lowercaseString];
        if ([l containsString:@"home"] || [l containsString:@"menubutton"]) {
            ABLog(@"[dump] %@ -%@ (args=%u)", cn, name, method_getNumberOfArguments(ms[i]) - 2);
        }
    }
    free(ms);
}

static void ABDumpAll(void) {
    for (NSString *cn in @[@"SpringBoard", @"SBUIController", @"SBMainSwitcherControllerCoordinator",
                           @"SBHomeHardwareButtonActions", @"SBHomeHardwareButton"]) {
        ABDumpClass(cn);
    }
}

static void ABGoHome(void) {
    UIApplication *app = [UIApplication sharedApplication];
    id uiCtl = ABShared(@"SBUIController", @"sharedInstance");
    int m = gP.homeMethod;
    ABLog(@"ABGoHome, метод=%d", m);

    if ((m == 0 || m == 1) && ABTrySel(app,   @"_simulateHomeButtonPress"))     return;
    if ((m == 0 || m == 2) && ABTrySel(uiCtl, @"clickedMenuButton"))            return;
    if ((m == 0 || m == 3) && ABTrySel(uiCtl, @"handleHomeButtonSinglePressUp")) return;

    ABLog(@"ни один способ выхода не сработал");
    ABDumpAll();
}

static void ABRegisterHomeListener(void) {
    static int tok;
    notify_register_dispatch(AB_HOME_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) {
        ABLog(@"получено уведомление gohome");
        ABGoHome();
    });
}

#pragma mark - Поиск текущего экрана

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
    if (top) {
        // 2. Поиск
        UISearchController *sc = top.navigationItem.searchController;
        if (sc && sc.isActive) {
            sc.active = NO;
            return;
        }

        // 3. WebView
        WKWebView *wv = ABFindWeb(top.view, win);
        if (wv && wv.canGoBack) {
            [wv goBack];
            return;
        }

        // 4. Navigation stack
        for (UIViewController *c = top; c; c = c.parentViewController) {
            if ([c isKindOfClass:[UINavigationController class]]) {
                UINavigationController *n = (UINavigationController *)c;
                if (n.viewControllers.count > 1) {
                    [n popViewControllerAnimated:YES];
                    return;
                }
            }
        }

        // 5. Модальный экран / алерт
        UIViewController *presenter = top.presentingViewController;
        if (presenter) {
            for (UIViewController *c = top; c; c = c.parentViewController) {
                if (c.isModalInPresentation) return;
            }
            [presenter dismissViewControllerAnimated:YES completion:nil];
            return;
        }
    }

    // 6. Корневой экран
    if (gP.rootAction == 0) notify_post(AB_HOME_NOTIFY);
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

#pragma mark - Собственный распознаватель жеста от края

@interface ABEdgeRecognizer : UIGestureRecognizer
@property (nonatomic, readonly) BOOL fromLeft;
@property (nonatomic, readonly) CGFloat distance;
@property (nonatomic, readonly) CGFloat velocity;   // pt/s внутрь экрана
@property (nonatomic, readonly) CGFloat touchY;
@end

@interface ABEdgeRecognizer ()
@property (nonatomic, readwrite) BOOL fromLeft;
@property (nonatomic, readwrite) CGFloat distance;
@property (nonatomic, readwrite) CGFloat velocity;
@property (nonatomic, readwrite) CGFloat touchY;
@end

@implementation ABEdgeRecognizer {
    CGPoint _start;
    UITouch *_touch;
    CGFloat _lastX;
    NSTimeInterval _lastT;
}

- (void)reset {
    [super reset];
    _touch = nil;
    self.distance = 0;
    self.velocity = 0;
}

- (BOOL)isActive {
    return self.state == UIGestureRecognizerStateBegan || self.state == UIGestureRecognizerStateChanged;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    if (_touch) return;

    if (!gP.enabled || gAppExcluded || event.allTouches.count > 1) {
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
    UITouch *t = touches.anyObject;
    UIView *v = self.view;
    CGPoint p = [t locationInView:v];
    CGFloat W = v.bounds.size.width;

    if (gP.left && p.x <= gP.edge) {
        self.fromLeft = YES;
    } else if (gP.right && p.x >= W - gP.edge) {
        self.fromLeft = NO;
    } else {
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
    _touch = t;
    _start = p;
    _lastX = p.x;
    _lastT = t.timestamp;
    self.velocity = 0;
    self.distance = 0;
    self.touchY = p.y;
    self.cancelsTouchesInView = gP.exclusive;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    if (!_touch || ![touches containsObject:_touch]) return;

    CGPoint p = [_touch locationInView:self.view];
    CGFloat dx = self.fromLeft ? (p.x - _start.x) : (_start.x - p.x);
    CGFloat dy = p.y - _start.y;

    NSTimeInterval now = _touch.timestamp;
    NSTimeInterval dt = now - _lastT;
    if (dt > 0.001) {
        CGFloat inst = (self.fromLeft ? (p.x - _lastX) : (_lastX - p.x)) / dt;
        self.velocity = self.velocity * 0.6 + inst * 0.4;
        _lastX = p.x;
        _lastT = now;
    }

    if (self.state == UIGestureRecognizerStatePossible) {
        if (dx < -8) { self.state = UIGestureRecognizerStateFailed; return; }                 // тянут от края
        if (fabs(dy) > 14 && fabs(dy) > dx) { self.state = UIGestureRecognizerStateFailed; return; } // вертикальный скролл
        if (dx >= 10 && dx > fabs(dy)) {
            self.distance = dx;
            self.touchY = p.y;
            self.state = UIGestureRecognizerStateBegan;
        }
    } else if ([self isActive]) {
        self.distance = MAX(0, dx);
        self.touchY = p.y;
        self.state = UIGestureRecognizerStateChanged;
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!_touch || ![touches containsObject:_touch]) return;
    self.state = [self isActive] ? UIGestureRecognizerStateEnded : UIGestureRecognizerStateFailed;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    if (!_touch || ![touches containsObject:_touch]) return;
    self.state = [self isActive] ? UIGestureRecognizerStateCancelled : UIGestureRecognizerStateFailed;
}

@end

#pragma mark - Обработчик жеста и анимация

@interface ABHandler : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *overlay;
@property (nonatomic, strong) CAShapeLayer *bump;
@property (nonatomic, strong) UIImageView *arrow;
@property (nonatomic, strong) UIImpactFeedbackGenerator *haptic;
@property (nonatomic, assign) BOOL left;
@property (nonatomic, assign) BOOL reached;
+ (instancetype)shared;
- (void)handlePan:(ABEdgeRecognizer *)g;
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
    self.overlay = nil; self.bump = nil; self.arrow = nil;
    self.left = left;
    self.reached = NO;

    if (gP.haptics) {
        self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [self.haptic prepare];
    } else {
        self.haptic = nil;
    }
    if (!gP.animation) return;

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
}

- (void)updateDist:(CGFloat)dist y:(CGFloat)y {
    CGFloat p = MIN(1.0, dist / gP.trigger);

    if (p >= 1.0 && !self.reached) {
        self.reached = YES;
        [self.haptic impactOccurred];
    } else if (p < 0.85) {
        self.reached = NO;
    }

    if (!self.overlay) return;
    CGFloat W = self.overlay.bounds.size.width;
    CGFloat H = self.overlay.bounds.size.height;
    y = MAX(60, MIN(H - 60, y));

    CGFloat depth = kMaxDepth * (1.0 - (1.0 - p) * (1.0 - p));

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.bump.path = ABPath(self.left, W, y, depth).CGPath;
    [CATransaction commit];

    CGFloat ax = self.left ? depth * 0.5 : W - depth * 0.5;
    self.arrow.center = CGPointMake(ax, y);
    self.arrow.alpha = MIN(1.0, depth / 26.0);
    CGFloat sc = 0.6 + 0.4 * p;
    self.arrow.transform = CGAffineTransformMakeScale(sc, sc);
}

- (void)finish:(BOOL)fire {
    UIView *o = self.overlay;
    CAShapeLayer *s = self.bump;
    UIImageView *arrow = self.arrow;
    BOOL left = self.left;
    self.overlay = nil; self.bump = nil; self.arrow = nil; self.haptic = nil;
    if (!o) return;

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

- (void)handlePan:(ABEdgeRecognizer *)g {
    UIWindow *win = (UIWindow *)g.view;
    UIGestureRecognizerState st = g.state;

    if (st == UIGestureRecognizerStateBegan) {
        [self beginInWindow:win left:g.fromLeft];
    }
    if (st == UIGestureRecognizerStateBegan || st == UIGestureRecognizerStateChanged) {
        [self updateDist:g.distance y:g.touchY];
    } else if (st == UIGestureRecognizerStateEnded) {
        BOOL fire = (g.distance >= gP.trigger) || (gP.fling && g.distance > 28 && g.velocity > 900);
        [self finish:fire];
        if (fire) ABPerformBack(win);
    } else if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        [self finish:NO];
    }
}

#pragma mark UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

// Режим "Приоритет": жесты-пэны приложения у края ждут, пока наш жест решит, начинаться ему или нет
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    if (!gP.exclusive) return NO;
    return [other isKindOfClass:[UIPanGestureRecognizer class]] ||
           [other isKindOfClass:[UISwipeGestureRecognizer class]];
}

@end

#pragma mark - Подключение жеста к окну

static void ABAttach(UIWindow *w) {
    if (!w || objc_getAssociatedObject(w, kAttachedKey)) return;
    if (w.windowLevel >= UIWindowLevelStatusBar) return;

    NSString *cn = NSStringFromClass([w class]);
    if ([cn containsString:@"Keyboard"] || [cn containsString:@"TextEffects"]) return;

    ABHandler *h = [ABHandler shared];
    ABEdgeRecognizer *g = [[ABEdgeRecognizer alloc] initWithTarget:h action:@selector(handlePan:)];
    g.delegate = h;
    g.delaysTouchesBegan = NO;
    g.delaysTouchesEnded = NO;
    g.cancelsTouchesInView = YES;
    [w addGestureRecognizer:g];
    objc_setAssociatedObject(w, kAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Хуки

%group App

%hook UIApplication
- (void)sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        for (UITouch *t in event.allTouches) {
            if (t.phase == UITouchPhaseBegan) ABAttach(t.window);
        }
    }
    %orig;
}
%end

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

%ctor {
    @autoreleasepool {
        ABLoadPrefs();
        NSString *proc = [[NSProcessInfo processInfo] processName];

        if ([proc isEqualToString:@"SpringBoard"]) {
            gIsSpringBoard = YES;
            ABRegisterHomeListener();
            ABRegisterPrefsNotify();
            ABLog(@"загружен в SpringBoard");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (gP.debug) ABDumpAll();
            });
            return;
        }

        // Только настоящие приложения (.app), без расширений и демонов
        NSString *path = [[NSBundle mainBundle] bundlePath];
        if (![path hasSuffix:@".app"]) return;

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIKeyboardWillShowNotification object:nil queue:nil
                    usingBlock:^(NSNotification *n) { gKeyboardVisible = YES; }];
        [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:nil
                    usingBlock:^(NSNotification *n) { gKeyboardVisible = NO; }];

        ABRegisterPrefsNotify();
        %init(App);
    }
}
