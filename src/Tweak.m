#import "Bridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <QuartzCore/QuartzCore.h>

typedef void (*NGHookFunction)(Class, SEL, IMP, IMP *);
static NGHookFunction gNGHook;

static BOOL NGIsClockHost(void);
static BOOL NGAllowsApplicationHooks(void);
static void NGVisitSwitches(UIView *root);
static void NGVisitSwitchesBounded(UIView *root, NSUInteger maxNodes);
static void NGClockNativeWithoutAnimation(void (^changes)(void));
static void NGInstallMethod(Class cls, SEL sel, IMP replacement, IMP *original);
static void NGInstallClockReuseHooks(void);

static BOOL NGIsClockHost(void) {
    static BOOL isClock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        isClock = [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobiletimer"];
    });
    return isClock;
}

static BOOL NGAllowsApplicationHooks(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *identifier = bundle.bundleIdentifier;
    NSString *path = bundle.bundlePath.lowercaseString;
    if (!identifier.length || ![path.pathExtension isEqualToString:@"app"] ||
        [path containsString:@".appex/"] || [path containsString:@".xpc/"] ||
        [bundle.infoDictionary[@"NSExtension"] isKindOfClass:NSDictionary.class] ||
        [identifier isEqualToString:@"com.apple.springboard"] ||
        [NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) return NO;
    NSString *procArg0 = NSProcessInfo.processInfo.arguments.firstObject.lowercaseString;
    if (procArg0.length && ([procArg0 containsString:@".appex/"] || [procArg0 containsString:@".xpc/"])) return NO;
    for (NSString *keyboard in @[@"com.tencent.wetype", @"com.sogou.sogouinput",
            @"com.baidu.inputMethod", @"com.baidu.inputMethodiPhone",
            @"com.iflytek.inputime", @"com.touchtype.swiftkey",
            @"com.google.ios.inputmethod", @"com.apple.Keyboard",
            @"com.apple.keyboard", @"com.apple.UIKit.KeyboardManagement"]) {
        if ([identifier isEqualToString:keyboard] ||
            [identifier hasPrefix:[keyboard stringByAppendingString:@"."]]) return NO;
    }
    return YES;
}

static void NGVisitSwitchesBounded(UIView *root, NSUInteger maxNodes) {
    if (!root || maxNodes == 0) return;
    enum { kCapNodes = 4096, kMaxDepth = 48 };
    NSUInteger limit = maxNodes > kCapNodes ? kCapNodes : maxNodes;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger depths[kCapNodes];
    depths[0] = 0;
    for (NSUInteger i = 0; i < queue.count && i < limit; i++) {
        UIView *view = queue[i];
        if ([view isKindOfClass:UISwitch.class]) {
            NGRefreshSwitch((UISwitch *)view);
            continue;
        }
        NSUInteger depth = depths[i];
        if (depth >= kMaxDepth) continue;
        NSArray<UIView *> *subviews = view.subviews;
        for (UIView *child in subviews) {
            if (queue.count >= limit) break;
            depths[queue.count] = depth + 1;
            [queue addObject:child];
        }
    }
}

static void NGVisitSwitches(UIView *root) {
    NGVisitSwitchesBounded(root, 4096);
}

void NGRefreshAllSwitches(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ NGRefreshAllSwitches(); });
        return;
    }
    if (!NGSwitchEnabled()) {
        NGRemoveAllSwitches();
        return;
    }
    UIApplication *app = UIApplication.sharedApplication;
    NSHashTable<UIWindow *> *seen = [NSHashTable weakObjectsHashTable];
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden && ![seen containsObject:window]) {
                [seen addObject:window];
                NGVisitSwitches(window);
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIWindow *> *legacyWindows = app.windows;
#pragma clang diagnostic pop
    for (UIWindow *window in legacyWindows) {
        if (!window.hidden && ![seen containsObject:window]) {
            [seen addObject:window];
            NGVisitSwitches(window);
        }
    }
}

static void (*gSWLayout)(id,SEL), (*gSWWindow)(id,SEL), (*gSWParent)(id,SEL);
static void (*gSWOn)(id,SEL,BOOL), (*gSWEnabled)(id,SEL,BOOL), (*gSWHidden)(id,SEL,BOOL);
static void (*gSWAlpha)(id,SEL,CGFloat), (*gSWInteraction)(id,SEL,BOOL);
static void (*gSWOnAnimated)(id,SEL,BOOL,BOOL);
static void (*gSWFrame)(id,SEL,CGRect), (*gSWBounds)(id,SEL,CGRect);
static void (*gSWCenter)(id,SEL,CGPoint);
static void (*gSWTransform)(id,SEL,CGAffineTransform);

static void NGSwitchFrame(UISwitch *s, SEL c, CGRect v) { if (gSWFrame) gSWFrame(s,c,v); if (NGSwitchEnabled()) NGSyncSwitchGeometry(s); else NGRemoveSwitch(s); }
static void NGSwitchBounds(UISwitch *s, SEL c, CGRect v) { if (gSWBounds) gSWBounds(s,c,v); if (NGSwitchEnabled()) NGSyncSwitchGeometry(s); else NGRemoveSwitch(s); }
static void NGSwitchCenter(UISwitch *s, SEL c, CGPoint v) { if (gSWCenter) gSWCenter(s,c,v); if (NGSwitchEnabled()) NGSyncSwitchGeometry(s); else NGRemoveSwitch(s); }
static void NGSwitchTransform(UISwitch *s, SEL c, CGAffineTransform v) { if (gSWTransform) gSWTransform(s,c,v); if (NGSwitchEnabled()) NGSyncSwitchGeometry(s); else NGRemoveSwitch(s); }

static void NGSwitchLayout(UISwitch *s,SEL c) { if (gSWLayout) gSWLayout(s,c); if (NGSwitchEnabled()) NGRefreshSwitch(s); else NGRemoveSwitch(s); }
static void NGSwitchWindow(UISwitch *s,SEL c) { if (gSWWindow) gSWWindow(s,c); if (NGSwitchEnabled()) NGRefreshSwitch(s); else NGRemoveSwitch(s); }
static void NGSwitchParent(UISwitch *s,SEL c) { if (gSWParent) gSWParent(s,c); if (NGSwitchEnabled()) NGRefreshSwitch(s); else NGRemoveSwitch(s); }

static void NGClockNativeWithoutAnimation(void (^changes)(void)) {
    [UIView performWithoutAnimation:^{
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        @try { changes(); } @finally { [CATransaction commit]; }
    }];
}

static void NGSwitchOn(UISwitch *s,SEL c,BOOL v) {
    if (!NGSwitchEnabled()) { if (gSWOn) gSWOn(s,c,v); return; }
    if (gSWOn) {
        if (NGClockHasSwitchOverlay(s)) NGClockNativeWithoutAnimation(^{ gSWOn(s,c,v); });
        else gSWOn(s,c,v);
    }
    NGScheduleSwitchSync(s);
}
static void NGSwitchOnAnimated(UISwitch *s,SEL c,BOOL v,BOOL a) {
    if (!NGSwitchEnabled()) { if (gSWOnAnimated) gSWOnAnimated(s,c,v,a); return; }
    if (gSWOnAnimated) {
        if (NGClockHasSwitchOverlay(s)) NGClockNativeWithoutAnimation(^{ gSWOnAnimated(s,c,v,NO); });
        else gSWOnAnimated(s,c,v,a);
    }
    NGScheduleSwitchSync(s);
}
static void NGHookSwitchEnabled(UISwitch *s,SEL c,BOOL v) { if (gSWEnabled) gSWEnabled(s,c,v); if (NGSwitchEnabled()) NGScheduleSwitchSync(s); else NGRemoveSwitch(s); }
static void NGSwitchHidden(UISwitch *s,SEL c,BOOL v) { if (gSWHidden) gSWHidden(s,c,v); if (NGSwitchEnabled()) NGRefreshSwitch(s); else NGRemoveSwitch(s); }
static void NGSwitchAlpha(UISwitch *s,SEL c,CGFloat v) {
    if (!NGSwitchEnabled()) { if (gSWAlpha) gSWAlpha(s,c,v); NGRemoveSwitch(s); return; }
    BOOL replaced = NGHandleSwitchAlpha(s,v);
    if (!gSWAlpha) return;
    if (replaced && NGIsClockHost()) {
        NGClockNativeWithoutAnimation(^{
            gSWAlpha(s,c,0);
            if ([s.layer animationForKey:@"opacity"]) [s.layer removeAnimationForKey:@"opacity"];
        });
    } else { gSWAlpha(s,c,replaced ? 0 : v); }
}
static void NGSwitchInteraction(UISwitch *s,SEL c,BOOL v) { if (gSWInteraction) gSWInteraction(s,c,v); if (NGSwitchEnabled()) NGRefreshSwitch(s); else NGRemoveSwitch(s); }

static void (*gAlarmPrepareForReuse)(id,SEL);
static UITableViewCell *(*gAlarmCellForRow)(id,SEL,UITableView *,NSIndexPath *);
static void NGAlarmPrepareForReuse(UITableViewCell *cell, SEL sel) {
    NGClockResetAlarmCell(cell);
    if (gAlarmPrepareForReuse) gAlarmPrepareForReuse(cell,sel);
}
static UITableViewCell *NGAlarmCellForRow(id controller, SEL sel, UITableView *table, NSIndexPath *path) {
    UITableViewCell *cell = gAlarmCellForRow(controller,sel,table,path);
    NGClockResetAlarmCell(cell);
    NGClockScheduleReplay(table);
    return cell;
}

static void NGInstallMethod(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls || !replacement || !original || *original) return;
    Method method = class_getInstanceMethod(cls,sel); if (!method) return;
    class_addMethod(cls,sel,method_getImplementation(method),method_getTypeEncoding(method));
    if (gNGHook) {
        gNGHook(cls,sel,replacement,original);
    } else {
        Method own = class_getInstanceMethod(cls,sel);
        if (!own) return;
        IMP prev = method_setImplementation(own, replacement);
        if (prev && prev != replacement) *original = prev;
    }
}

static void (*gVCDidAppear)(id, SEL, BOOL);
static void NGViewControllerDidAppear(UIViewController *vc, SEL sel, BOOL animated) {
    if (gVCDidAppear) gVCDidAppear(vc, sel, animated);
    if (!NGSwitchEnabled() || NGIsClockHost()) return;
    UIView *view = vc.viewIfLoaded;
    if (view && view.window) NGVisitSwitchesBounded(view, 1024);
}

static void NGInstallClockReuseHooks(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobiletimer"]) return;
    NGInstallMethod(NSClassFromString(@"MTAAlarmTableViewCell"), @selector(prepareForReuse),
                    (IMP)NGAlarmPrepareForReuse, (IMP *)&gAlarmPrepareForReuse);
    NGInstallMethod(NSClassFromString(@"MTAAlarmTableViewController"), @selector(tableView:cellForRowAtIndexPath:),
                    (IMP)NGAlarmCellForRow, (IMP *)&gAlarmCellForRow);
}

static void NGChanged(__unused CFNotificationCenterRef center, __unused void *observer,
                      __unused CFStringRef name, __unused const void *object, __unused CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{ NGPreferencesReload(); NGRefreshAll(); });
}

#ifndef NG_TESTING
__attribute__((constructor)) static void NGInitialize(void) {
    if (!NGAllowsApplicationHooks()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NGPreferencesReload();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),NULL,NGChanged,
            CFSTR("com.ning.theseusswitch/changed"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        gNGHook = (NGHookFunction)dlsym(RTLD_DEFAULT,"MSHookMessageEx");
        if (!gNGHook) {
            NSMutableArray<NSString *> *hookLibs = [NSMutableArray array];
            NSString *prefix = NGInstallPrefixPath();
            if (prefix.length) {
                [hookLibs addObject:[prefix stringByAppendingPathComponent:@"usr/lib/libsubstrate.dylib"]];
                [hookLibs addObject:[prefix stringByAppendingPathComponent:@"usr/lib/libellekit.dylib"]];
            }
            [hookLibs addObjectsFromArray:@[@"/usr/lib/libsubstrate.dylib",
                                            @"/var/jb/usr/lib/libsubstrate.dylib",
                                            @"/var/jb/usr/lib/libellekit.dylib",
                                            @"/usr/lib/libellekit.dylib"]];
            for (NSString *path in hookLibs) {
                void *handle = dlopen(path.UTF8String,RTLD_NOW|RTLD_LOCAL);
                if (handle) gNGHook = (NGHookFunction)dlsym(handle,"MSHookMessageEx");
                if (gNGHook) break;
            }
        }
        Class sw = UISwitch.class;
        NGInstallMethod(sw,@selector(layoutSubviews),(IMP)NGSwitchLayout,(IMP *)&gSWLayout);
        NGInstallMethod(sw,@selector(didMoveToWindow),(IMP)NGSwitchWindow,(IMP *)&gSWWindow);
        NGInstallMethod(sw,@selector(didMoveToSuperview),(IMP)NGSwitchParent,(IMP *)&gSWParent);
        NGInstallMethod(sw,@selector(setOn:),(IMP)NGSwitchOn,(IMP *)&gSWOn);
        NGInstallMethod(sw,@selector(setOn:animated:),(IMP)NGSwitchOnAnimated,(IMP *)&gSWOnAnimated);
        NGInstallMethod(sw,@selector(setEnabled:),(IMP)NGHookSwitchEnabled,(IMP *)&gSWEnabled);
        NGInstallMethod(sw,@selector(setHidden:),(IMP)NGSwitchHidden,(IMP *)&gSWHidden);
        NGInstallMethod(sw,@selector(setAlpha:),(IMP)NGSwitchAlpha,(IMP *)&gSWAlpha);
        NGInstallMethod(sw,@selector(setUserInteractionEnabled:),(IMP)NGSwitchInteraction,(IMP *)&gSWInteraction);
        if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobiletimer"]) {
            NGInstallMethod(sw,@selector(setFrame:),(IMP)NGSwitchFrame,(IMP *)&gSWFrame);
            NGInstallMethod(sw,@selector(setBounds:),(IMP)NGSwitchBounds,(IMP *)&gSWBounds);
            NGInstallMethod(sw,@selector(setCenter:),(IMP)NGSwitchCenter,(IMP *)&gSWCenter);
            NGInstallMethod(sw,@selector(setTransform:),(IMP)NGSwitchTransform,(IMP *)&gSWTransform);
            NGInstallMethod(UIViewController.class,@selector(viewDidAppear:),(IMP)NGViewControllerDidAppear,(IMP *)&gVCDidAppear);
        }
        NGInstallClockReuseHooks();
        if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobiletimer"])
            dispatch_async(dispatch_get_main_queue(), ^{ NGInstallClockReuseHooks(); });
        __block BOOL didInitialDelayScan = NO;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *note) {
            NGRefreshAllSwitches();
            if (!didInitialDelayScan) {
                didInitialDelayScan = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    NGRefreshAllSwitches();
                });
            }
        }];
    });
}
#endif
