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
        [bundle.infoDictionary[@"NSExtension"] isKindOfClass:NSDictionary.class]) return NO;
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

/* remaining implementation retained from project baseline */
