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
#import <dlfcn.h>
#import <unistd.h>
#import <math.h>
#import <mach/mach_time.h>

#define AB_DOMAIN       "com.androidback.tweak"
#define AB_PREFS_NOTIFY "com.androidback.tweak/ReloadPrefs"
#define AB_HOME_NOTIFY  "com.androidback.gohome"
#define AB_HID_NOTIFY   "com.androidback.hid"
#define AB_REPORT_NOTIFY "com.androidback.report"
#define AB_STATE_NOTIFY  "com.androidback.prefs"
#define AB_EXCL_NOTIFY   "com.androidback.excluded"
#define AB_TAG          0x41424B
#define AB_LOG_PATH     @"/var/tmp/AndroidBack.log"

static const CGFloat kMaxDepth = 52.0;
static BOOL gKeyboardVisible = NO;
static BOOL gIsSpringBoard   = NO;
static BOOL gAppExcluded     = NO;
static NSTimeInterval gIgnoreUntil = 0; // пока идёт эмуляция жеста, свои касания игнорируем
static const void *kAttachedKey = &kAttachedKey;

#pragma mark - Настройки

typedef struct {
    BOOL enabled, left, right, fling, haptics, animation, exclusive, debug;
    CGFloat edge, trigger;
    int rootAction;   // 0 = домой, 1 = ничего
    int homeMethod;   // 0 = авто, 1 = _simulateHomeButtonPressWithCompletion:, 2 = coordinator handleHomeButtonPress, 3 = _returnToHomeScreenWithCompletion:
    CGFloat arrowOffset;
    int exitMode;     // 0 = выходить сразу, 1 = двойной свайп
    BOOL universal;   // эмуляция родного свайпа назад, если ничего не нашлось
} ABPrefs;

static ABPrefs gP = { YES, YES, YES, YES, YES, YES, YES, NO, 28.0, 80.0, 0, 0, 24.0, 0, YES };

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

static void ABApplyPublishedPrefs(void);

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
    gP.arrowOffset = MAX(0.0, MIN(80.0, ABNum(@"arrowOffset", 24.0)));
    gP.exitMode = (int)ABNum(@"exitMode", 0);
    gP.universal = ABBool(@"universal", YES);

    gAppExcluded = NO;
    NSString *ex = ABGet(@"excluded");
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if ([ex isKindOfClass:[NSString class]] && bid.length) {
        NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@", \n\t;"];
        for (NSString *s in [ex componentsSeparatedByCharactersInSet:sep]) {
            if (s.length && [s caseInsensitiveCompare:bid] == NSOrderedSame) { gAppExcluded = YES; break; }
        }
    }
    if (!gIsSpringBoard) ABApplyPublishedPrefs();
}

static uint64_t ABHash(NSString *str, uint64_t seed) {
    uint64_t h = 1469598103934665603ULL ^ seed;
    const char *c = [[str lowercaseString] UTF8String];
    while (c && *c) { h ^= (uint8_t)*c++; h *= 1099511628211ULL; }
    return h;
}

// SpringBoard читает настройки и раздаёт их приложениям через состояние Darwin-уведомления
// (песочница не даёт сторонним приложениям читать нашу plist)
static void ABPublishPrefs(void) {
    uint64_t st = 1ULL << 9;
    if (gP.enabled)   st |= 1ULL << 0;
    if (gP.left)      st |= 1ULL << 1;
    if (gP.right)     st |= 1ULL << 2;
    if (gP.fling)     st |= 1ULL << 3;
    if (gP.haptics)   st |= 1ULL << 4;
    if (gP.animation) st |= 1ULL << 5;
    if (gP.exclusive) st |= 1ULL << 6;
    if (gP.debug)     st |= 1ULL << 7;
    if (gP.universal) st |= 1ULL << 8;
    st |= (uint64_t)MAX(0, MIN(63,  (int)lround(gP.edge)))        << 10;
    st |= (uint64_t)MAX(0, MIN(255, (int)lround(gP.trigger)))     << 16;
    st |= (uint64_t)MAX(0, MIN(127, (int)lround(gP.arrowOffset))) << 24;
    st |= (uint64_t)(gP.rootAction & 3) << 31;
    st |= (uint64_t)(gP.homeMethod & 7) << 33;
    st |= (uint64_t)(gP.exitMode & 3)   << 36;

    uint64_t bloom = 0;
    NSString *ex = ABGet(@"excluded");
    if ([ex isKindOfClass:[NSString class]]) {
        NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@", \n\t;"];
        for (NSString *b in [ex componentsSeparatedByCharactersInSet:sep]) {
            if (!b.length) continue;
            bloom |= 1ULL << (ABHash(b, 1) % 64);
            bloom |= 1ULL << (ABHash(b, 2) % 64);
        }
    }
    static int tok = -1, tokEx = -1;
    if (tok < 0)   notify_register_check(AB_STATE_NOTIFY, &tok);
    if (tokEx < 0) notify_register_check(AB_EXCL_NOTIFY, &tokEx);
    if (tokEx >= 0) notify_set_state(tokEx, bloom);
    if (tok >= 0)   notify_set_state(tok, st);
    notify_post(AB_STATE_NOTIFY);
}

// В приложении: берём настройки из состояния, которое выставил SpringBoard
static void ABApplyPublishedPrefs(void) {
    int tok = -1;
    if (notify_register_check(AB_STATE_NOTIFY, &tok) != NOTIFY_STATUS_OK) return;
    uint64_t st = 0;
    notify_get_state(tok, &st);
    notify_cancel(tok);
    if (!(st & (1ULL << 9))) return;      // SpringBoard ещё ничего не раздал
    gP.enabled   = (st >> 0) & 1;
    gP.left      = (st >> 1) & 1;
    gP.right     = (st >> 2) & 1;
    gP.fling     = (st >> 3) & 1;
    gP.haptics   = (st >> 4) & 1;
    gP.animation = (st >> 5) & 1;
    gP.exclusive = (st >> 6) & 1;
    gP.debug     = (st >> 7) & 1;
    gP.universal = (st >> 8) & 1;
    gP.edge        = MAX(10.0, (CGFloat)((st >> 10) & 63));
    gP.trigger     = MAX(40.0, (CGFloat)((st >> 16) & 255));
    gP.arrowOffset = (CGFloat)((st >> 24) & 127);
    gP.rootAction  = (int)((st >> 31) & 3);
    gP.homeMethod  = (int)((st >> 33) & 7);
    gP.exitMode    = (int)((st >> 36) & 3);

    int tokEx = -1;
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (bid.length && notify_register_check(AB_EXCL_NOTIFY, &tokEx) == NOTIFY_STATUS_OK) {
        uint64_t bloom = 0;
        notify_get_state(tokEx, &bloom);
        notify_cancel(tokEx);
        uint64_t b1 = 1ULL << (ABHash(bid, 1) % 64), b2 = 1ULL << (ABHash(bid, 2) % 64);
        if ((bloom & b1) && (bloom & b2)) gAppExcluded = YES;
    }
}

static void ABRegisterPrefsNotify(void) {
    static int tok, tok2;
    notify_register_dispatch(AB_PREFS_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) {
        ABLoadPrefs();
        if (gIsSpringBoard) ABPublishPrefs();
    });
    if (!gIsSpringBoard) {
        notify_register_dispatch(AB_STATE_NOTIFY, &tok2, dispatch_get_main_queue(), ^(int t) {
            ABLoadPrefs();
        });
    }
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
    SEL sel = NSSelectorFromString(selName);
    if (target && [target respondsToSelector:sel]) {
        ABLog(@"вызов -[%@ %@]", NSStringFromClass([target class]), selName);
        ((void (*)(id, SEL))objc_msgSend)(target, sel);
        return YES;
    }
    ABLog(@"нет селектора %@ у %@", selName, target ? NSStringFromClass([target class]) : @"(nil)");
    return NO;
}

// вариант с одним аргументом-блоком completion
static BOOL ABTrySelBlock(id target, NSString *selName) {
    SEL sel = NSSelectorFromString(selName);
    if (target && [target respondsToSelector:sel]) {
        ABLog(@"вызов -[%@ %@]", NSStringFromClass([target class]), selName);
        void (^done)(void) = ^{ ABLog(@"%@ completion", selName); };
        ((void (*)(id, SEL, id))objc_msgSend)(target, sel, done);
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
    id coord = ABShared(@"SBMainSwitcherControllerCoordinator", @"sharedInstance");
    if (!coord) coord = ABShared(@"SBMainSwitcherControllerCoordinator", @"sharedInstanceIfExists");
    int m = gP.homeMethod;
    ABLog(@"ABGoHome, метод=%d", m);

    if ((m == 0 || m == 1) && ABTrySelBlock(app, @"_simulateHomeButtonPressWithCompletion:")) return;
    if ((m == 0 || m == 2) && ABTrySel(coord,    @"handleHomeButtonPress"))                    return;
    if ((m == 0 || m == 3) && ABTrySelBlock(app, @"_returnToHomeScreenWithCompletion:"))       return;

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

#pragma mark - Эмуляция касаний через HID (выполняется в SpringBoard)

typedef void *ABHIDEvent;
typedef void *ABHIDClient;
static ABHIDEvent (*fDigitizer)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
                                double, double, double, double, double, Boolean, Boolean, uint32_t);
static ABHIDEvent (*fFinger)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                             double, double, double, double, double, Boolean, Boolean, uint32_t);
static void (*fAppend)(ABHIDEvent, ABHIDEvent, uint32_t);
static void (*fSetInt)(ABHIDEvent, uint32_t, int);
static void (*fSetSender)(ABHIDEvent, uint64_t);
static ABHIDClient (*fClientCreate)(CFAllocatorRef);
static void (*fDispatch)(ABHIDClient, ABHIDEvent);
static ABHIDClient gHIDClient = NULL;

static BOOL ABHIDInit(void) {
    static BOOL tried = NO;
    if (tried) return gHIDClient != NULL;
    tried = YES;
    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!h) h = RTLD_DEFAULT;
    fDigitizer    = (__typeof__(fDigitizer))dlsym(h, "IOHIDEventCreateDigitizerEvent");
    fFinger       = (__typeof__(fFinger))dlsym(h, "IOHIDEventCreateDigitizerFingerEvent");
    fAppend       = (__typeof__(fAppend))dlsym(h, "IOHIDEventAppendEvent");
    fSetInt       = (__typeof__(fSetInt))dlsym(h, "IOHIDEventSetIntegerValue");
    fSetSender    = (__typeof__(fSetSender))dlsym(h, "IOHIDEventSetSenderID");
    fClientCreate = (__typeof__(fClientCreate))dlsym(h, "IOHIDEventSystemClientCreate");
    fDispatch     = (__typeof__(fDispatch))dlsym(h, "IOHIDEventSystemClientDispatchEvent");
    ABLog(@"HID символы: %d %d %d %d %d %d %d", fDigitizer != 0, fFinger != 0, fAppend != 0, fSetInt != 0,
          fSetSender != 0, fClientCreate != 0, fDispatch != 0);
    if (fDigitizer && fFinger && fAppend && fSetInt && fSetSender && fClientCreate && fDispatch) {
        gHIDClient = fClientCreate(kCFAllocatorDefault);
    }
    ABLog(@"HID клиент: %p", gHIDClient);
    return gHIDClient != NULL;
}

// phase: 0 = касание, 1 = движение, 2 = отпускание; координаты нормализованы (0...1), портрет
static void ABHIDSend(double nx, double ny, int phase) {
    uint64_t t = mach_absolute_time();
    BOOL touching = (phase != 2);
    uint32_t mask = (phase == 1) ? 0x4 /*position*/ : (0x1 /*range*/ | 0x2 /*touch*/);

    ABHIDEvent parent = fDigitizer(kCFAllocatorDefault, t, 3 /*hand*/, 0, 0, 0x2, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    fSetInt(parent, 0xb0019 /*IsDisplayIntegrated*/, 1);
    ABHIDEvent finger = fFinger(kCFAllocatorDefault, t, 1, 2, mask, nx, ny, 0, 0, 0, touching, touching, 0);
    fAppend(parent, finger, 0);
    fSetSender(parent, 0xDEFACEDBEEFFECE5ULL);
    fDispatch(gHIDClient, parent);
    CFRelease(finger);
    CFRelease(parent);
}

static void ABHIDAfter(double sec, dispatch_block_t b) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), b);
}

// Перетаскивание пальцем из (x0,y0) в (x1,y1), координаты нормализованы
static void ABHIDDrag(double x0, double y0, double x1, double y1, double dur) {
    if (!ABHIDInit()) { ABLog(@"HID недоступен"); return; }
    int steps = MAX(6, (int)(dur / 0.016));
    ABHIDSend(x0, y0, 0);
    for (int i = 1; i <= steps; i++) {
        double k = (double)i / steps;
        double e = 1.0 - (1.0 - k) * (1.0 - k);
        ABHIDAfter(0.02 + dur * k, ^{ ABHIDSend(x0 + (x1 - x0) * e, y0 + (y1 - y0) * e, 1); });
    }
    ABHIDAfter(0.02 + dur + 0.03, ^{ ABHIDSend(x1, y1, 2); });
}

// Свайп от левого края вправо, как делает палец
static void ABHIDSwipeBack(void) {
    ABLog(@"эмуляция свайпа назад");
    ABHIDDrag(0.008, 0.5, 0.708, 0.5, 0.12);
}

static void ABHIDTap(double nx, double ny) {
    if (!ABHIDInit()) { ABLog(@"HID недоступен"); return; }
    ABLog(@"эмуляция тапа %.3f %.3f", nx, ny);
    ABHIDSend(nx, ny, 0);
    ABHIDAfter(0.06, ^{ ABHIDSend(nx, ny, 2); });
}

static NSString *ABStepName(int c) {
    switch (c) {
        case 1: return @"закрыта клавиатура";
        case 2: return @"UIKit (pop/dismiss/поиск/web)";
        case 3: return @"pop найденного UINavigationController";
        case 4: return @"нажата кнопка назад/закрыть";
        case 5: return @"эмуляция свайпа назад СРАБОТАЛА";
        case 6: return @"тап над панелью СРАБОТАЛ";
        case 7: return @"свайп вниз по оверлею СРАБОТАЛ";
        case 8: return @"ничего не нашлось -> выход домой";
        case 10: return @"свайп вниз по панели СРАБОТАЛ";
        case 9: return @"вернулись на первую вкладку";
    }
    return @"?";
}

static void ABRegisterReportListener(void) {
    static int tok;
    notify_register_dispatch(AB_REPORT_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) {
        uint64_t st = 0;
        notify_get_state(t, &st);
        int code = (int)(st & 0xFF);
        int pid = (int)(st >> 8);
        char path[1024] = {0};
        static int (*pidpath)(int, void *, uint32_t);
        if (!pidpath) pidpath = (__typeof__(pidpath))dlsym(RTLD_DEFAULT, "proc_pidpath");
        if (pidpath) pidpath(pid, path, sizeof(path));
        NSString *p = [NSString stringWithUTF8String:path] ?: @"?";
        ABLog(@"[отчёт] %@: %@", [p lastPathComponent], ABStepName(code));
    });
}

static void ABRegisterHIDListener(void) {
    static int tok;
    notify_register_dispatch(AB_HID_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) {
        uint64_t st = 0;
        notify_get_state(t, &st);
        int cmd = (int)((st >> 32) & 0xF);
        double nx = (double)(st & 0xFFFF) / 65535.0;
        double ny = (double)((st >> 16) & 0xFFFF) / 65535.0;
        ABLog(@"hid cmd=%d nx=%.3f ny=%.3f", cmd, nx, ny);
        if (cmd == 2) ABHIDTap(nx, ny);
        else if (cmd == 3) { ABLog(@"эмуляция свайпа вниз"); ABHIDDrag(nx, ny, nx, MIN(0.92, ny + 0.5), 0.14); }
        else ABHIDSwipeBack();
    });
}

#pragma mark - Клавиатура (через first responder, а не через уведомления)

@interface UIResponder (ABFirst)
- (void)ab_captureFirst:(id)sender;
@end
static __weak UIResponder *gFirstResponder = nil;
@implementation UIResponder (ABFirst)
- (void)ab_captureFirst:(id)sender { gFirstResponder = self; }
@end

static UIResponder *ABFirstResponder(void) {
    gFirstResponder = nil;
    [[UIApplication sharedApplication] sendAction:@selector(ab_captureFirst:) to:nil from:nil forEvent:nil];
    return gFirstResponder;
}

#pragma mark - Видимость

static BOOL ABViewOnScreen(UIView *v, UIWindow *win) {
    if (!v.window || v.hidden || v.alpha < 0.01) return NO;
    CGRect r = CGRectIntersection([v convertRect:v.bounds toView:win], win.bounds);
    return !CGRectIsNull(r) && r.size.width > 1 && r.size.height > 1;
}

static BOOL ABVCVisible(UIViewController *vc, UIWindow *win) {
    if (!vc.isViewLoaded || !ABViewOnScreen(vc.view, win)) return NO;
    CGRect r = CGRectIntersection([vc.view convertRect:vc.view.bounds toView:win], win.bounds);
    return r.size.width * r.size.height > win.bounds.size.width * win.bounds.size.height * 0.15;
}

static WKWebView *ABFindWeb(UIView *v, UIWindow *win) {
    if ([v isKindOfClass:[WKWebView class]] && ABViewOnScreen(v, win)) {
        CGRect r = CGRectIntersection([v convertRect:v.bounds toView:win], win.bounds);
        if (r.size.width * r.size.height > win.bounds.size.width * win.bounds.size.height * 0.4) {
            return (WKWebView *)v;
        }
    }
    for (UIView *sub in [v.subviews reverseObjectEnumerator]) {
        WKWebView *w = ABFindWeb(sub, win);
        if (w) return w;
    }
    return nil;
}

#pragma mark - Уровень 1: стандартные контроллеры UIKit (рекурсивно, включая дочерние)

static BOOL ABModalLocked(UIViewController *vc) {
    for (UIViewController *c = vc; c; c = c.parentViewController) {
        if (c.isModalInPresentation) return YES;
    }
    return NO;
}

// Пытается вернуться назад внутри поддерева vc. Возвращает YES, если что-то сделано.
static BOOL ABBackInside(UIViewController *vc, UIWindow *win, int depth) {
    if (!vc || depth > 14) return NO;

    // 1. Всё, что показано поверх (модалки, шиты, алерты)
    UIViewController *pres = vc.presentedViewController;
    if (pres && !pres.isBeingDismissed) {
        if (ABBackInside(pres, win, depth + 1)) return YES;
        if (ABModalLocked(pres)) return YES;       // закрывать нельзя — просто "съедаем" жест
        [vc dismissViewControllerAnimated:YES completion:nil];
        return YES;
    }

    // 2. Активный поиск
    UISearchController *sc = vc.navigationItem.searchController;
    if (sc && sc.isActive) { sc.active = NO; return YES; }

    // 3. Контейнеры
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *n = (UINavigationController *)vc;
        if (ABBackInside(n.topViewController, win, depth + 1)) return YES;
        if (n.viewControllers.count > 1) { [n popViewControllerAnimated:YES]; return YES; }
        return NO;
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        UITabBarController *tbc = (UITabBarController *)vc;
        if (ABBackInside(tbc.selectedViewController, win, depth + 1)) return YES;
        // Android: "назад" на не-главной вкладке возвращает на главную
        if (tbc.viewControllers.count > 1 && tbc.selectedIndex != 0 && tbc.selectedIndex != NSNotFound) {
            tbc.selectedIndex = 0;
            return YES;
        }
        return NO;
    }
    for (UIViewController *c in [vc.childViewControllers reverseObjectEnumerator]) {
        if (!ABVCVisible(c, win)) continue;
        if (ABBackInside(c, win, depth + 1)) return YES;
    }

    // 4. WebView в листовом контроллере
    if (vc.childViewControllers.count == 0 && vc.isViewLoaded) {
        WKWebView *wv = ABFindWeb(vc.view, win);
        if (wv && wv.canGoBack) { [wv goBack]; return YES; }
    }
    return NO;
}

#pragma mark - Уровень 3: поиск кнопки "Назад" / "Закрыть" в видимом интерфейсе

static NSString *ABNorm(NSString *str) {
    NSString *l = str.lowercaseString;
    NSMutableString *o = [NSMutableString string];
    NSCharacterSet *letters = [NSCharacterSet letterCharacterSet];
    for (NSUInteger i = 0; i < l.length; i++) {
        unichar ch = [l characterAtIndex:i];
        if ([letters characterIsMember:ch]) [o appendFormat:@"%C", ch];
    }
    return o;
}

static BOOL ABMatchesBack(UIView *v) {
    static NSSet *words, *symbols;
    static NSArray *frags;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        words   = [NSSet setWithArray:@[@"back", @"goback", @"navigateup", @"назад", @"close", @"закрыть",
                                        @"dismiss", @"cancel", @"отмена"]];
        symbols = [NSSet setWithArray:@[@"×", @"✕", @"✖", @"✗", @"‹", @"<", @"←", @"〈"]];
        frags   = @[@"backbutton", @"btnback", @"backbtn", @"navback", @"navigationback", @"navbarback",
                    @"closebutton", @"btnclose", @"closebtn", @"dismissbutton"];
    });

    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (v.accessibilityLabel.length)      [cands addObject:v.accessibilityLabel];
    if (v.accessibilityIdentifier.length) [cands addObject:v.accessibilityIdentifier];
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = ((UIButton *)v).currentTitle;
        if (t.length) [cands addObject:t];
    }
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSString *c in cands) {
        NSString *t = [c stringByTrimmingCharactersInSet:ws];
        if ([symbols containsObject:t]) return YES;
        NSString *n = ABNorm(t);
        if (!n.length) continue;
        if ([words containsObject:n]) return YES;
        for (NSString *f in frags) if ([n containsString:f]) return YES;
    }
    return NO;
}

static BOOL ABHittable(UIView *v, UIWindow *win) {
    if (!ABViewOnScreen(v, win)) return NO;
    CGRect r = [v convertRect:v.bounds toView:win];
    if (r.size.width < 10 || r.size.height < 10) return NO;
    CGPoint c = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
    if (!CGRectContainsPoint(win.bounds, c)) return NO;
    UIView *hit = [win hitTest:c withEvent:nil];
    return hit && (hit == v || [hit isDescendantOfView:v] || [v isDescendantOfView:hit]);
}

// Обход от переднего плана к заднему: сначала то, что визуально сверху
static UIView *ABFindBackButton(UIView *v, UIWindow *win, int *budget) {
    if ((*budget)-- <= 0 || v.hidden || v.alpha < 0.01) return nil;
    for (UIView *sub in [v.subviews reverseObjectEnumerator]) {
        UIView *r = ABFindBackButton(sub, win, budget);
        if (r) return r;
    }
    if (v != win && ABMatchesBack(v) && ABHittable(v, win)) return v;
    return nil;
}

static BOOL ABActivate(UIView *v) {
    SEL nodeSel = NSSelectorFromString(@"asyncdisplaykit_node");
    SEL sendSel = NSSelectorFromString(@"sendActionsForControlEvents:withEvent:");
    int steps = 0;
    for (UIView *c = v; c && steps < 5; c = c.superview, steps++) {
        if ([c isKindOfClass:[UIControl class]]) {
            ABLog(@"UIControl %@", NSStringFromClass([c class]));
            [(UIControl *)c sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        if ([c respondsToSelector:nodeSel]) {                   // Texture / AsyncDisplayKit (Telegram и др.)
            id node = ((id (*)(id, SEL))objc_msgSend)(c, nodeSel);
            if (node && [node respondsToSelector:sendSel]) {
                ABLog(@"ASControlNode %@", NSStringFromClass([node class]));
                ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(node, sendSel, (NSUInteger)(1 << 6), nil); // TouchUpInside
                return YES;
            }
        }
    }
    if ([v accessibilityActivate]) { ABLog(@"accessibilityActivate"); return YES; }
    return NO;
}

#pragma mark - Диагностика (копируется в буфер обмена, если включена отладка)

static void ABDumpVC(UIViewController *vc, int depth, NSMutableString *out) {
    if (!vc || depth > 10 || out.length > 2500) return;
    NSString *pad = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    [out appendFormat:@"%@%@", pad, NSStringFromClass([vc class])];
    if ([vc isKindOfClass:[UINavigationController class]]) {
        [out appendFormat:@" [stack=%lu]", (unsigned long)((UINavigationController *)vc).viewControllers.count];
    }
    [out appendString:@"\n"];
    for (UIViewController *c in vc.childViewControllers) ABDumpVC(c, depth + 1, out);
    if (vc.presentedViewController) {
        [out appendFormat:@"%@ ^presented:\n", pad];
        ABDumpVC(vc.presentedViewController, depth + 1, out);
    }
}

static void ABDumpLabels(UIView *v, UIWindow *win, NSMutableString *out, int *left) {
    if (*left <= 0 || v.hidden || v.alpha < 0.01) return;
    NSString *lab = v.accessibilityLabel, *ident = v.accessibilityIdentifier;
    NSString *title = [v isKindOfClass:[UIButton class]] ? ((UIButton *)v).currentTitle : nil;
    if ((lab.length || ident.length || title.length) && ABViewOnScreen(v, win)) {
        CGRect r = [v convertRect:v.bounds toView:win];
        [out appendFormat:@"- %@ | l=%@ | id=%@ | t=%@ | (%.0f,%.0f %.0fx%.0f)\n",
         NSStringFromClass([v class]), lab ?: @"", ident ?: @"", title ?: @"",
         r.origin.x, r.origin.y, r.size.width, r.size.height];
        (*left)--;
    }
    for (UIView *sub in [v.subviews reverseObjectEnumerator]) ABDumpLabels(sub, win, out, left);
}

static void ABCopyDump(UIWindow *win) {
    NSMutableString *o = [NSMutableString string];
    [o appendFormat:@"AndroidBack dump\nbundle: %@\nwindows:", [[NSBundle mainBundle] bundleIdentifier]];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        [o appendFormat:@" %@(%.0f)", NSStringFromClass([w class]), w.windowLevel];
    }
    [o appendString:@"\nVC tree:\n"];
    ABDumpVC(win.rootViewController, 0, o);
    [o appendString:@"window subviews:\n"];
    NSUInteger n = 0;
    for (UIView *sv in [win.subviews reverseObjectEnumerator]) {
        if (n++ >= 6) break;
        [o appendFormat:@"- %@ (%.0f,%.0f %.0fx%.0f) subviews=%lu\n", NSStringFromClass([sv class]),
         sv.frame.origin.x, sv.frame.origin.y, sv.frame.size.width, sv.frame.size.height, (unsigned long)sv.subviews.count];
    }
    [o appendString:@"labels:\n"];
    int left = 30;
    ABDumpLabels(win, win, o, &left);
    [UIPasteboard generalPasteboard].string = o;
}

#pragma mark - Корневой экран: выход (с подтверждением двойным свайпом, если нужно)

static void ABShowToastText(UIWindow *win, NSString *text) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    l.textColor = [UIColor whiteColor];
    l.textAlignment = NSTextAlignmentCenter;
    CGSize sz = [l sizeThatFits:CGSizeMake(win.bounds.size.width - 80, 40)];

    UIView *box = [UIView new];
    box.userInteractionEnabled = NO;
    box.tag = AB_TAG;
    box.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.9];
    box.layer.cornerRadius = (sz.height + 16) / 2;
    CGFloat w = sz.width + 32, h = sz.height + 16;
    box.frame = CGRectMake((win.bounds.size.width - w) / 2,
                           win.bounds.size.height - win.safeAreaInsets.bottom - 90 - h, w, h);
    l.frame = CGRectInset(box.bounds, 16, 8);
    [box addSubview:l];
    box.alpha = 0;
    [win addSubview:box];

    [UIView animateWithDuration:0.15 animations:^{ box.alpha = 1; } completion:^(BOOL f) {
        [UIView animateWithDuration:0.25 delay:1.3 options:0 animations:^{ box.alpha = 0; }
                         completion:^(BOOL f2) { [box removeFromSuperview]; }];
    }];
}

static void ABShowToast(UIWindow *win) {
    BOOL ru = [[NSLocale preferredLanguages].firstObject hasPrefix:@"ru"];
    ABShowToastText(win, ru ? @"Проведите ещё раз для выхода" : @"Swipe again to exit");
}

// при включённой диагностике показывает, какой путь выбрал твик
static void ABDebugToast(UIWindow *win, NSString *t) {
    if (gP.debug) ABShowToastText(win, [@"AB: " stringByAppendingString:t]);
}

static void ABRootAction(UIWindow *win) {
    if (gP.rootAction != 0) return;
    BOOL confirm = (gP.exitMode == 1);
    if (confirm) {
        static NSTimeInterval last = 0;
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        if (now - last > 1.8) {
            last = now;
            ABShowToast(win);
            return;
        }
        last = 0;
    }
    ABDebugToast(win, @"домой");
    notify_post(AB_HOME_NOTIFY);
}

#pragma mark - Уровень 4: универсальная эмуляция родного свайпа назад

static inline NSUInteger ABMix(NSUInteger h, NSUInteger v) { return (h ^ v) * 1099511628211ULL; }

// Структура видимых вью. Содержимое прокручиваемых списков (ленты, чаты, видео) НЕ учитывается,
// иначе постоянно меняющийся контент выглядит как "приложение отреагировало".
static NSUInteger ABFPWalk(UIView *v, int depth, int *budget, NSUInteger h) {
    if ((*budget)-- <= 0 || depth > 9 || v.hidden || v.tag == AB_TAG) return h;
    h = ABMix(h, (NSUInteger)(__bridge void *)v);
    if ([v isKindOfClass:[UIScrollView class]]) return h;
    h = ABMix(h, (NSUInteger)v.subviews.count);
    for (UIView *sub in v.subviews) h = ABFPWalk(sub, depth + 1, budget, h);
    return h;
}

// Дерево контроллеров: стеки навигации, дочерние, показанные поверх, выбранные вкладки
static NSUInteger ABFPVC(UIViewController *vc, int depth, NSUInteger h) {
    if (!vc || depth > 12) return h;
    h = ABMix(h, (NSUInteger)(__bridge void *)vc);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *c in ((UINavigationController *)vc).viewControllers) {
            h = ABMix(h, (NSUInteger)(__bridge void *)c);
        }
    }
    if ([vc isKindOfClass:[UITabBarController class]]) h = ABMix(h, ((UITabBarController *)vc).selectedIndex);
    for (UIViewController *c in vc.childViewControllers) h = ABFPVC(c, depth + 1, h);
    if (vc.presentedViewController) h = ABFPVC(vc.presentedViewController, depth + 1, ABMix(h, 77));
    return h;
}

static NSUInteger ABFingerprint(UIWindow *win) {
    int budget = 2500;
    NSUInteger a = ABFPWalk(win, 0, &budget, 1469598103934665603ULL);
    return ABFPVC(win.rootViewController, 0, ABMix(a, 99));
}

static void ABSendCmd(int cmd, CGFloat nx, CGFloat ny) {
    static int token = -1;
    if (token < 0 && notify_register_check(AB_HID_NOTIFY, &token) != NOTIFY_STATUS_OK) token = -1;
    if (token >= 0) {
        nx = MAX(0, MIN(1, nx));
        ny = MAX(0, MIN(1, ny));
        uint64_t st = ((uint64_t)cmd << 32)
                    | ((uint64_t)(uint16_t)lround(ny * 65535.0) << 16)
                    | (uint64_t)(uint16_t)lround(nx * 65535.0);
        notify_set_state(token, st);
    }
    gIgnoreUntil = [NSProcessInfo processInfo].systemUptime + (cmd == 2 ? 0.35 : 0.65);
    notify_post(AB_HID_NOTIFY);
}

static BOOL ABRoundedTop(UIView *v) {
    if (v.layer.cornerRadius >= 8) return YES;
    int n = 0;
    for (UIView *sub in v.subviews) {
        if (n++ > 6) break;
        if (sub.layer.cornerRadius >= 8 && sub.bounds.size.width >= v.bounds.size.width * 0.9 &&
            sub.bounds.size.height >= v.bounds.size.height * 0.8) return YES;
    }
    return NO;
}

// Нижняя панель (комментарии, шит): широкая, закруглённая, прижата к низу, не на весь экран
static UIView *ABFindSheet(UIView *v, UIWindow *win, int depth) {
    if (depth > 6 || v.hidden || v.alpha < 0.01 || v.tag == AB_TAG) return nil;
    CGFloat W = win.bounds.size.width, H = win.bounds.size.height;
    if (v != win) {
        CGRect r = [v convertRect:v.bounds toView:win];
        if (r.size.width >= W * 0.9 && r.size.height >= H * 0.25 && r.size.height <= H * 0.92 &&
            r.origin.y >= H * 0.08 && CGRectGetMaxY(r) >= H * 0.97 && ABRoundedTop(v)) return v;
    }
    for (UIView *sub in [v.subviews reverseObjectEnumerator]) {
        UIView *r = ABFindSheet(sub, win, depth + 1);
        if (r) return r;
    }
    return nil;
}

static void ABReport(int code) {
    if (!gP.debug) return;
    static int token = -1;
    if (token < 0 && notify_register_check(AB_REPORT_NOTIFY, &token) != NOTIFY_STATUS_OK) { token = -1; return; }
    notify_set_state(token, ((uint64_t)getpid() << 8) | (uint64_t)code);
    notify_post(AB_REPORT_NOTIFY);
}

static void ABAfter(double sec, dispatch_block_t b) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), b);
}

// Контроллеры, которые не подключены как дочерние: ищем по иерархии вью, спереди назад
static BOOL ABBackViaViews(UIView *v, UIWindow *win, int depth, int *budget) {
    if (depth > 60 || (*budget)-- <= 0 || v.hidden || v.alpha < 0.01 || v.tag == AB_TAG) return NO;
    for (UIView *sub in [v.subviews reverseObjectEnumerator]) {
        if (ABBackViaViews(sub, win, depth + 1, budget)) return YES;
    }
    UIResponder *r = v.nextResponder;
    if ([r isKindOfClass:[UINavigationController class]] && ((UIViewController *)r).view == v) {
        UINavigationController *n = (UINavigationController *)r;
        if (n.viewControllers.count > 1 && ABVCVisible(n, win)) {
            [n popViewControllerAnimated:YES];
            return YES;
        }
    }
    return NO;
}

// Полноэкранная вьюшка, добавленная прямо в окно (лайтбоксы, просмотр фото и т.п.)
static UIView *ABFindWindowOverlay(UIWindow *win) {
    UIView *rootView = win.rootViewController.view;
    CGFloat area = win.bounds.size.width * win.bounds.size.height;
    for (UIView *v in [win.subviews reverseObjectEnumerator]) {
        if (v == rootView || v.tag == AB_TAG || v.hidden || v.alpha < 0.05) continue;
        NSString *cn = NSStringFromClass([v class]);
        if ([cn hasPrefix:@"UITransition"] || [cn hasPrefix:@"UILayoutContainer"] ||
            [cn hasPrefix:@"UIDropShadow"] || [cn hasPrefix:@"_UI"]) continue;
        CGRect r = CGRectIntersection(v.frame, win.bounds);
        if (!CGRectIsNull(r) && r.size.width * r.size.height >= area * 0.8) return v;
    }
    return nil;
}

// UITabBar, не привязанный к UITabBarController (самописные контейнеры): первая вкладка
static BOOL ABBackToFirstTabBar(UIView *v, UIWindow *win, int depth, int *budget) {
    if (depth > 40 || (*budget)-- <= 0 || v.hidden || v.alpha < 0.01 || v.tag == AB_TAG) return NO;
    if ([v isKindOfClass:[UITabBar class]] && ABViewOnScreen(v, win)) {
        UITabBar *tb = (UITabBar *)v;
        UITabBarItem *first = tb.items.firstObject;
        if (tb.items.count > 1 && first && tb.selectedItem && tb.selectedItem != first) {
            tb.selectedItem = first;
            if ([tb.delegate respondsToSelector:@selector(tabBar:didSelectItem:)]) [tb.delegate tabBar:tb didSelectItem:first];
            return YES;
        }
        return NO;
    }
    for (UIView *sub in [v.subviews reverseObjectEnumerator]) {
        if (ABBackToFirstTabBar(sub, win, depth + 1, budget)) return YES;
    }
    return NO;
}

#pragma mark - Самописная панель вкладок (TikTok, Instagram и т.п.)

static BOOL ABIsSelectedView(UIView *v) {
    if ([v isKindOfClass:[UIControl class]] && ((UIControl *)v).isSelected) return YES;
    return (v.accessibilityTraits & UIAccessibilityTraitSelected) != 0;
}

static BOOL ABSelectedDeep(UIView *v, int depth) {
    if (ABIsSelectedView(v)) return YES;
    if (depth <= 0) return NO;
    for (UIView *sub in v.subviews) if (ABSelectedDeep(sub, depth - 1)) return YES;
    return NO;
}

static void ABCollectBottom(UIView *v, UIWindow *win, NSMutableArray<UIView *> *out, int depth, int *budget) {
    if (depth > 30 || (*budget)-- <= 0 || v.hidden || v.alpha < 0.05 || v.tag == AB_TAG) return;
    CGFloat W = win.bounds.size.width, H = win.bounds.size.height;
    if (v != win && v.userInteractionEnabled) {
        CGRect r = [v convertRect:v.bounds toView:win];
        if (r.size.width >= 24 && r.size.width <= W * 0.35 && r.size.height >= 30 && r.size.height <= 110 &&
            CGRectGetMidY(r) >= H * 0.86 && CGRectGetMaxY(r) <= H + 1 &&
            ([v isKindOfClass:[UIControl class]] || v.accessibilityLabel.length || v.gestureRecognizers.count)) {
            [out addObject:v];
            return;
        }
    }
    for (UIView *sub in v.subviews) ABCollectBottom(sub, win, out, depth + 1, budget);
}

// Нижний ряд из 3-7 кнопок = панель вкладок. Если выбрана не первая, возвращаем первую.
static UIView *ABFindFirstTabToTap(UIWindow *win) {
    NSMutableArray<UIView *> *c = [NSMutableArray array];
    int budget = 6000;
    ABCollectBottom(win, win, c, 0, &budget);
    if (c.count < 3) return nil;

    NSMutableArray<UIView *> *best = nil;
    for (UIView *a in c) {
        CGFloat ay = CGRectGetMidY([a convertRect:a.bounds toView:win]);
        NSMutableArray<UIView *> *band = [NSMutableArray array];
        for (UIView *o in c) {
            if (fabs(CGRectGetMidY([o convertRect:o.bounds toView:win]) - ay) < 8) [band addObject:o];
        }
        if (band.count > best.count) best = band;
    }
    if (best.count < 3 || best.count > 7) return nil;

    [best sortUsingComparator:^NSComparisonResult(UIView *x, UIView *y) {
        CGFloat ax = CGRectGetMidX([x convertRect:x.bounds toView:win]);
        CGFloat bx = CGRectGetMidX([y convertRect:y.bounds toView:win]);
        return ax < bx ? NSOrderedAscending : NSOrderedDescending;
    }];
    CGFloat minX = CGRectGetMidX([best.firstObject convertRect:[best.firstObject bounds] toView:win]);
    CGFloat maxX = CGRectGetMidX([best.lastObject convertRect:[best.lastObject bounds] toView:win]);
    if (maxX - minX < win.bounds.size.width * 0.45) return nil;

    BOOL anySelected = NO;
    for (UIView *t in best) if (ABSelectedDeep(t, 2)) { anySelected = YES; break; }
    if (!anySelected || ABSelectedDeep(best.firstObject, 2)) return nil;   // состояние не видно или уже на первой
    return best.firstObject;
}

#pragma mark - Цепочка стадий (каждая проверяется; выход домой всегда последний)

static BOOL gReplayBusy = NO;
static NSTimeInterval gReplayStart = 0;
static BOOL gTabStepDisabled = NO;
static NSUInteger gFailSigs[6];
static int gFailIdx = 0;

static BOOL ABSigKnownFail(NSUInteger s) {
    for (int i = 0; i < 6; i++) if (gFailSigs[i] == s) return YES;
    return NO;
}
static void ABSigAddFail(NSUInteger s) {
    if (!ABSigKnownFail(s)) gFailSigs[gFailIdx++ % 6] = s;
}

// Нижняя панель по тому, что реально лежит под пальцем в нижней части экрана
// (комментарии TikTok и подобные: у них нет ни скругления, ни системных признаков шита)
static UIView *ABFindPanelByHit(UIWindow *win) {
    CGFloat W = win.bounds.size.width, H = win.bounds.size.height;
    UIView *hit = [win hitTest:CGPointMake(W * 0.5, H * 0.78) withEvent:nil];
    UIView *best = nil;
    for (UIView *v = hit; v && v != win; v = v.superview) {
        CGRect r = [v convertRect:v.bounds toView:win];
        if (r.size.width >= W * 0.85 && r.size.height >= H * 0.2 && r.size.height <= H * 0.85 &&
            r.origin.y >= H * 0.18 && CGRectGetMaxY(r) >= H * 0.9) best = v;
    }
    return best;
}

// Самообучение: если в этом приложении эмуляция свайпа ни разу не сработала, перестаём тратить на неё время
static BOOL ABReplayWorthTrying(void) {
    static int skipped = 0;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d integerForKey:@"AB_replayOK"] > 0 || [d integerForKey:@"AB_replayFail"] < 3) return YES;
    return (++skipped % 6) == 0;       // изредка проверяем снова
}
static void ABStatInc(NSString *k) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setInteger:[d integerForKey:k] + 1 forKey:k];
}

static void ABRunStage(UIWindow *win, int stage, NSUInteger sig0) {
    if (!win) { gReplayBusy = NO; return; }
    __weak UIWindow *ww = win;
    NSUInteger fp = ABFingerprint(win);
    BOOL canHID = gP.universal && win.bounds.size.width < win.bounds.size.height;
    CGFloat W = win.bounds.size.width, H = win.bounds.size.height;
    const NSUInteger kPanelSalt = 0xA5A5A5;

    switch (stage) {
        case 0: {   // родной свайп от левого края (его понимает почти любое приложение)
            if (!canHID || ABSigKnownFail(sig0) || !ABReplayWorthTrying()) break;
            ABDebugToast(win, @"эмуляция свайпа");
            ABSendCmd(1, 0, 0.5);
            ABAfter(0.32, ^{
                UIWindow *w = ww;
                if (!w) { gReplayBusy = NO; return; }
                if (ABFingerprint(w) != fp) { ABStatInc(@"AB_replayOK"); ABReport(5); gReplayBusy = NO; return; }
                ABStatInc(@"AB_replayFail");
                ABSigAddFail(sig0);
                ABRunStage(w, 1, sig0);
            });
            return;
        }
        case 1: {   // нижняя панель (комментарии, шиты): тап над ней
            if (!canHID || ABSigKnownFail(sig0 ^ kPanelSalt)) break;
            UIView *panel = ABFindSheet(win, win, 0) ?: ABFindPanelByHit(win);
            if (!panel) break;
            CGRect r = [panel convertRect:panel.bounds toView:win];
            ABDebugToast(win, @"тап над панелью");
            ABSendCmd(2, 0.5, (r.origin.y / 2.0) / H);
            ABAfter(0.35, ^{
                UIWindow *w = ww;
                if (!w) { gReplayBusy = NO; return; }
                if (ABFingerprint(w) != fp) { ABReport(6); gReplayBusy = NO; return; }
                ABRunStage(w, 2, sig0);
            });
            return;
        }
        case 2: {   // та же панель: потянуть вниз за верхнюю часть (закрывается жестом)
            if (!canHID || ABSigKnownFail(sig0 ^ kPanelSalt)) break;
            UIView *panel = ABFindSheet(win, win, 0) ?: ABFindPanelByHit(win);
            if (!panel) break;
            CGRect r = [panel convertRect:panel.bounds toView:win];
            ABDebugToast(win, @"свайп вниз по панели");
            ABSendCmd(3, 0.5, MIN(0.9, (r.origin.y + 36.0) / H));
            ABAfter(0.4, ^{
                UIWindow *w = ww;
                if (!w) { gReplayBusy = NO; return; }
                if (ABFingerprint(w) != fp) { ABReport(10); gReplayBusy = NO; return; }
                ABSigAddFail(sig0 ^ kPanelSalt);
                ABRunStage(w, 3, sig0);
            });
            return;
        }
        case 3: {   // полноэкранный оверлей (просмотр фото): свайп вниз
            if (!canHID || !ABFindWindowOverlay(win)) break;
            ABDebugToast(win, @"свайп вниз");
            ABSendCmd(3, 0.5, 0.3);
            ABAfter(0.4, ^{
                UIWindow *w = ww;
                if (!w) { gReplayBusy = NO; return; }
                if (ABFingerprint(w) != fp) { ABReport(7); gReplayBusy = NO; return; }
                ABRunStage(w, 4, sig0);
            });
            return;
        }
        case 4: {   // не на главной вкладке: нажать первую вкладку
            if (!canHID || gTabStepDisabled) break;
            UIView *tab = ABFindFirstTabToTap(win);
            if (!tab) break;
            CGRect r = [tab convertRect:tab.bounds toView:win];
            __weak UIView *wt = tab;
            ABDebugToast(win, @"на главную вкладку");
            ABSendCmd(2, CGRectGetMidX(r) / W, CGRectGetMidY(r) / H);
            ABAfter(0.35, ^{
                UIWindow *w = ww;
                if (!w) { gReplayBusy = NO; return; }
                UIView *t = wt;
                if ((t && ABSelectedDeep(t, 2)) || ABFingerprint(w) != fp) { ABReport(9); gReplayBusy = NO; return; }
                gTabStepDisabled = YES;       // нажатие не подействовало: больше не пробуем в этом приложении
                ABRunStage(w, 5, sig0);
            });
            return;
        }
        default: {  // больше некуда возвращаться: выход сразу
            gReplayBusy = NO;
            ABReport(8);
            ABRootAction(win);
            return;
        }
    }
    ABRunStage(win, stage + 1, sig0);   // шаг неприменим: сразу следующий, без ожидания
}

static void ABReplayChain(UIWindow *win) {
    NSTimeInterval nowT = [NSProcessInfo processInfo].systemUptime;
    if (gReplayBusy && nowT - gReplayStart > 4.0) gReplayBusy = NO;   // защита от залипания
    if (gReplayBusy) return;
    gReplayBusy = YES;
    gReplayStart = nowT;
    ABRunStage(win, 0, ABFingerprint(win));
}

#pragma mark - Действие "Назад"

static void ABPerformBack(UIWindow *win) {
    // 0. Клавиатура: только если реально есть поле ввода в фокусе
    UIResponder *fr = ABFirstResponder();
    if (fr && [fr conformsToProtocol:@protocol(UIKeyInput)]) {
        ABDebugToast(win, @"клавиатура");
        ABReport(1);
        [win endEditing:YES];
        return;
    }

    // 1. Стандартные контроллеры UIKit (рекурсивно)
    if (ABBackInside(win.rootViewController, win, 0)) {
        ABDebugToast(win, @"UIKit");
        ABReport(2);
        return;
    }

    // 1б. Контроллеры навигации, найденные по иерархии вью (нестандартные контейнеры)
    int vb = 8000;
    if (ABBackViaViews(win, win, 0, &vb)) {
        ABDebugToast(win, @"pop (по вью)");
        ABReport(3);
        return;
    }

    // 1в. UITabBar вне UITabBarController: вернуться на первую вкладку
    int tbb = 8000;
    if (ABBackToFirstTabBar(win, win, 0, &tbb)) {
        ABDebugToast(win, @"первая вкладка");
        ABReport(9);
        return;
    }

    // 2. Кнопка "Назад"/"Закрыть" в интерфейсе (с проверкой, что экран изменился)
    int budget = 6000;
    UIView *btn = ABFindBackButton(win, win, &budget);
    if (btn) {
        NSUInteger fp0 = ABFingerprint(win);
        if (ABActivate(btn)) {
            ABDebugToast(win, @"кнопка");
            __weak UIWindow *ww = win;
            ABAfter(0.5, ^{
                UIWindow *w = ww;
                if (!w) return;
                if (ABFingerprint(w) != fp0) { ABReport(4); return; }
                ABReplayChain(w);
            });
            return;
        }
    }

    // 3. Универсально: родной свайп назад / панель / оверлей, иначе выход
    if (gP.debug) ABCopyDump(win);
    ABReplayChain(win);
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

    if ([NSProcessInfo processInfo].systemUptime < gIgnoreUntil) {   // идёт эмуляция жеста
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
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
    self.overlay = nil; self.arrow = nil;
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
    UIColor *fg = dark ? [UIColor whiteColor] : [UIColor blackColor];
    UIColor *sh = dark ? [UIColor blackColor] : [UIColor whiteColor];

    UIView *o = [[UIView alloc] initWithFrame:win.bounds];
    o.userInteractionEnabled = NO;
    o.tag = AB_TAG;
    o.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightBold];
    UIImage *img = [UIImage systemImageNamed:(left ? @"chevron.left" : @"chevron.right") withConfiguration:cfg];
    UIImageView *arrow = [[UIImageView alloc] initWithImage:img];
    arrow.tintColor = fg;
    arrow.alpha = 0;
    // тонкая тень в противоположном цвете, чтобы стрелка читалась на любом фоне
    arrow.layer.shadowColor = sh.CGColor;
    arrow.layer.shadowOpacity = 0.6;
    arrow.layer.shadowRadius = 3;
    arrow.layer.shadowOffset = CGSizeZero;
    [o addSubview:arrow];

    [win addSubview:o];
    [win bringSubviewToFront:o];

    self.overlay = o;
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

    CGFloat inset = gP.arrowOffset;
    CGFloat ax = self.left ? inset + depth * 0.5 : W - inset - depth * 0.5;
    self.arrow.center = CGPointMake(ax, y);
    self.arrow.alpha = MIN(1.0, depth / 26.0);
    CGFloat sc = 0.6 + 0.4 * p;
    self.arrow.transform = CGAffineTransformMakeScale(sc, sc);
}

- (void)finish:(BOOL)fire {
    UIView *o = self.overlay;
    UIImageView *arrow = self.arrow;
    self.overlay = nil; self.arrow = nil; self.haptic = nil;
    if (!o) return;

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
        NSString *proc = [[NSProcessInfo processInfo] processName];
        gIsSpringBoard = [proc isEqualToString:@"SpringBoard"];   // до чтения настроек
        ABLoadPrefs();

        if ([proc isEqualToString:@"SpringBoard"]) {
            gIsSpringBoard = YES;
            ABPublishPrefs();
            ABRegisterHomeListener();
            ABRegisterHIDListener();
            ABRegisterReportListener();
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
