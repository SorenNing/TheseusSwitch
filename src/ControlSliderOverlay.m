#import "Bridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>

static char kNGSliderVisualKey;
static char kNGSliderInstalledKey;
static Class gNGSliderVisualClass;
static IMP gNGSliderLayoutIMP, gNGSliderWindowIMP, gNGSliderParentIMP;
static IMP gNGSliderValueIMP, gNGSliderEnabledIMP, gNGSliderHiddenIMP;
static IMP gNGSliderAlphaIMP, gNGSliderInteractionIMP;
static IMP gNGSliderTraitIMP;
static void NGTraitSlider(UIView *source, SEL sel, id previous);
static IMP gNGSliderBeginIMP, gNGSliderContinueIMP, gNGSliderEndIMP, gNGSliderCancelIMP;

static void NGSyncSlider(UIView *source);
static BOOL gNGSliderIntegrationEnabled;
static void NGInstallSliderHook(Class cls, SEL sel, IMP implementation);
void NGRefreshSlider(UISlider *source);

static BOOL NGSliderEligible(UIView *source) {
    if (!source || source.window == nil || source.hidden || source.alpha <= 0.01 ||
        CGRectIsEmpty(source.bounds) || ![(UIControl *)source isEnabled] || !source.userInteractionEnabled) return NO;
    return NGHasMetalLibrary();
}

static void NGAttachSlider(UIView *source, BOOL create) {
    if (!NSThread.isMainThread || !source) return;
    UIView *visual = objc_getAssociatedObject(source, &kNGSliderVisualKey);
    if (!NGSliderEligible(source)) {
        if (visual) {
            if ([(id)visual respondsToSelector:@selector(setNativeTracking:cancelled:)]) {
                ((void(*)(id,SEL,BOOL,BOOL))objc_msgSend)(visual, @selector(setNativeTracking:cancelled:), NO, YES);
            }
            [visual removeFromSuperview];
            objc_setAssociatedObject(source, &kNGSliderVisualKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    if (!visual && !create) return;
    if (!gNGSliderVisualClass) gNGSliderVisualClass = NSClassFromString(@"NGSliderVisual");
    if (!visual) {
        if (!gNGSliderVisualClass) return;
        visual = [[gNGSliderVisualClass alloc] initWithFrame:source.bounds];
        if (!visual) return;
        objc_setAssociatedObject(source, &kNGSliderVisualKey, visual, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGRect frame = source.bounds;
    visual.bounds = frame;
    visual.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    visual.transform = CGAffineTransformIdentity;
    visual.alpha = 1.0;
    visual.hidden = NO;
    visual.userInteractionEnabled = NO;
    visual.accessibilityElementsHidden = YES;
    if (visual.superview != source) {
        [source addSubview:visual];
    }
    [source sendSubviewToBack:visual];
    if (objc_getAssociatedObject(source, &kNGSliderInstalledKey) != (id)visual) {
        objc_setAssociatedObject(source, &kNGSliderInstalledKey, visual, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ((void(*)(id,SEL,id))objc_msgSend)(visual, @selector(attachTo:), source);
    } else {
        ((void(*)(id,SEL))objc_msgSend)(visual, @selector(synchronize));
    }
}

static void NGSyncSlider(UIView *source) {
    if (!NSThread.isMainThread || !source) return;
    if (!gNGSliderIntegrationEnabled) {
        NGRefreshSlider((UISlider *)source);
        return;
    }
    UIView *visual = objc_getAssociatedObject(source, &kNGSliderVisualKey);
    if (!visual || !source.window || source.hidden || source.alpha <= 0.01 ||
        CGRectIsEmpty(source.bounds) || ![(UIControl *)source isEnabled] || !source.userInteractionEnabled) {
        NGAttachSlider(source, NO);
        if (!visual) return;
    } else {
        NGAttachSlider(source, YES);
    }
    visual = objc_getAssociatedObject(source, &kNGSliderVisualKey);
    if (visual) ((void(*)(id,SEL))objc_msgSend)(visual, @selector(synchronize));
}

#define NGNEXT(type, name, ...) do { if (name) ((type)name)(__VA_ARGS__); } while (0)
static void NGSLayout(UIView *s, SEL c) {
    NGNEXT(void(*)(id,SEL), gNGSliderLayoutIMP, s, c);
    NGSyncSlider(s);
}
static void NGWindow(UIView *s, SEL c) {
    NGNEXT(void(*)(id,SEL), gNGSliderWindowIMP, s, c);
    if (s.window == nil) {
        UIView *visual = objc_getAssociatedObject(s, &kNGSliderVisualKey);
        if (visual) {
            ((void(*)(id,SEL,BOOL,BOOL))objc_msgSend)(visual, @selector(setNativeTracking:cancelled:), NO, YES);
            [visual removeFromSuperview];
            objc_setAssociatedObject(s, &kNGSliderVisualKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } else NGSyncSlider(s);
}
static void NGSuperview(UIView *s, SEL c, UIView *p) {
    NGNEXT(void(*)(id,SEL,UIView *), gNGSliderParentIMP, s, c, p);
    NGSyncSlider(s);
}
static void NGValue(UIView *s, SEL c, float v, BOOL a) {
    NGNEXT(void(*)(id,SEL,float,BOOL), gNGSliderValueIMP, s, c, v, a);
    UIView *visual = objc_getAssociatedObject(s, &kNGSliderVisualKey);
    if (visual) ((void(*)(id,SEL))objc_msgSend)(visual, @selector(synchronize));
}
static void NGSetEnabled(UIView *s, SEL c, BOOL v) {
    NGNEXT(void(*)(id,SEL,BOOL), gNGSliderEnabledIMP, s, c, v);
    NGSyncSlider(s);
}
static void NGHidden(UIView *s, SEL c, BOOL v) {
    NGNEXT(void(*)(id,SEL,BOOL), gNGSliderHiddenIMP, s, c, v);
    NGSyncSlider(s);
}
static void NGAlpha(UIView *s, SEL c, CGFloat v) {
    NGNEXT(void(*)(id,SEL,CGFloat), gNGSliderAlphaIMP, s, c, v);
    NGSyncSlider(s);
}
static void NGInteraction(UIView *s, SEL c, BOOL v) {
    NGNEXT(void(*)(id,SEL,BOOL), gNGSliderInteractionIMP, s, c, v);
    NGSyncSlider(s);
}
static void NGTraitSlider(UIView *s, SEL c, id previous) {
    NGNEXT(void(*)(id,SEL,id), gNGSliderTraitIMP, s, c, previous);
    NGSyncSlider(s);
}
static void NGBegin(UIView *s, SEL c, UITouch *t, UIEvent *e) {
    UIView *v = objc_getAssociatedObject(s, &kNGSliderVisualKey);
    if (v) ((void(*)(id,SEL,BOOL,BOOL))objc_msgSend)(v, @selector(setNativeTracking:cancelled:), YES, NO);
    NGNEXT(void(*)(id,SEL,UITouch *,UIEvent *), gNGSliderBeginIMP, s, c, t, e);
}
static void NGContinue(UIView *s, SEL c, UITouch *t, UIEvent *e) {
    UIView *v = objc_getAssociatedObject(s, &kNGSliderVisualKey);
    NGNEXT(void(*)(id,SEL,UITouch *,UIEvent *), gNGSliderContinueIMP, s, c, t, e);
    if (v) ((void(*)(id,SEL))objc_msgSend)(v, @selector(updateTrackingValue));
}
static void NGEnd(UIView *s, SEL c, UITouch *t, UIEvent *e) {
    NGNEXT(void(*)(id,SEL,UITouch *,UIEvent *), gNGSliderEndIMP, s, c, t, e);
    UIView *v = objc_getAssociatedObject(s, &kNGSliderVisualKey);
    if (v) ((void(*)(id,SEL,BOOL,BOOL))objc_msgSend)(v, @selector(setNativeTracking:cancelled:), NO, NO);
}
static void NGCancel(UIView *s, SEL c, UIEvent *e) {
    UIView *v = objc_getAssociatedObject(s, &kNGSliderVisualKey);
    if (v) ((void(*)(id,SEL,BOOL,BOOL))objc_msgSend)(v, @selector(setNativeTracking:cancelled:), NO, YES);
    NGNEXT(void(*)(id,SEL,UIEvent *), gNGSliderCancelIMP, s, c, e);
}

static void NGInstallSliderHook(Class cls, SEL sel, IMP impl) {
    if (!cls || !sel || !impl) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    class_addMethod(cls, sel, method_getImplementation(m), method_getTypeEncoding(m));
    method_setImplementation(class_getInstanceMethod(cls, sel), impl);
}

// Installed hooks stay one-shot; the preference controls whether visuals are present.

void NGSetSliderIntegrationEnabled(BOOL enabled) {
    gNGSliderIntegrationEnabled = enabled;
}

void NGRefreshSlider(UISlider *source) {
    if (!source) return;
    if (!gNGSliderIntegrationEnabled) {
        UIView *visual = objc_getAssociatedObject(source, &kNGSliderVisualKey);
        if (visual) {
            ((void(*)(id,SEL,BOOL,BOOL))objc_msgSend)(visual, @selector(setNativeTracking:cancelled:), NO, YES);
            [visual removeFromSuperview];
            objc_setAssociatedObject(source, &kNGSliderVisualKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(source, &kNGSliderInstalledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    NGSyncSlider(source);
}

void NGInstallSliderIntegration(void) {
    gNGSliderIntegrationEnabled = NGSwitchEnabled();
    if (!gNGSliderIntegrationEnabled) return;
    static dispatch_once_t sliderOnce;
    dispatch_once(&sliderOnce, ^{
    Class cls = UISlider.class;
    gNGSliderLayoutIMP = class_getMethodImplementation(cls, @selector(layoutSubviews));
    gNGSliderWindowIMP = class_getMethodImplementation(cls, @selector(didMoveToWindow));
    gNGSliderParentIMP = class_getMethodImplementation(cls, @selector(didMoveToSuperview));
    gNGSliderValueIMP = class_getMethodImplementation(cls, @selector(setValue:animated:));
    gNGSliderEnabledIMP = class_getMethodImplementation(cls, @selector(setEnabled:));
    gNGSliderHiddenIMP = class_getMethodImplementation(cls, @selector(setHidden:));
    gNGSliderAlphaIMP = class_getMethodImplementation(cls, @selector(setAlpha:));
    gNGSliderInteractionIMP = class_getMethodImplementation(cls, @selector(setUserInteractionEnabled:));
    gNGSliderBeginIMP = class_getMethodImplementation(cls, @selector(beginTrackingWithTouch:withEvent:));
    gNGSliderContinueIMP = class_getMethodImplementation(cls, @selector(continueTrackingWithTouch:withEvent:));
    gNGSliderEndIMP = class_getMethodImplementation(cls, @selector(endTrackingWithTouch:withEvent:));
    gNGSliderCancelIMP = class_getMethodImplementation(cls, @selector(cancelTrackingWithEvent:));
    gNGSliderTraitIMP = class_getMethodImplementation(cls, @selector(traitCollectionDidChange:));
    NGInstallSliderHook(cls, @selector(layoutSubviews), (IMP)NGSLayout);
    NGInstallSliderHook(cls, @selector(didMoveToWindow), (IMP)NGWindow);
    NGInstallSliderHook(cls, @selector(didMoveToSuperview), (IMP)NGSuperview);
    NGInstallSliderHook(cls, @selector(setValue:animated:), (IMP)NGValue);
    NGInstallSliderHook(cls, @selector(setEnabled:), (IMP)NGSetEnabled);
    NGInstallSliderHook(cls, @selector(setHidden:), (IMP)NGHidden);
    NGInstallSliderHook(cls, @selector(setAlpha:), (IMP)NGAlpha);
    NGInstallSliderHook(cls, @selector(setUserInteractionEnabled:), (IMP)NGInteraction);
    NGInstallSliderHook(cls, @selector(beginTrackingWithTouch:withEvent:), (IMP)NGBegin);
    NGInstallSliderHook(cls, @selector(continueTrackingWithTouch:withEvent:), (IMP)NGContinue);
    NGInstallSliderHook(cls, @selector(endTrackingWithTouch:withEvent:), (IMP)NGEnd);
    NGInstallSliderHook(cls, @selector(cancelTrackingWithEvent:), (IMP)NGCancel);
    NGInstallSliderHook(cls, @selector(traitCollectionDidChange:), (IMP)NGTraitSlider);
    });
}
