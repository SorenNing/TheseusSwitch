#import "Bridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>

static char kNGBindingKey, kNGClockReplayKey;
static NSHashTable<UISwitch *> *gNGBoundSwitches;
static NSHashTable<UISwitch *> *NGBoundSwitches(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gNGBoundSwitches = [NSHashTable weakObjectsHashTable]; });
    return gNGBoundSwitches;
}
static BOOL NGIsClock(void) {
    static BOOL isClock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        isClock = [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobiletimer"];
    });
    return isClock;
}
static Class NGAlarmCellClass(void) {
    static Class cls;
    if (!cls) cls = NSClassFromString(@"MTAAlarmTableViewCell");
    return cls;
}
static Class NGSwitchComponentClass(void) {
    static Class cls;
    if (!cls) cls = NSClassFromString(@"NGTheseusSwitch");
    return cls;
}
#if NG_CLOCK_TRACE
static void NGClockTrace(UISwitch *source, UIView *overlay, NSString *event) {
    if (!NGIsClock()) return;
    NSMutableArray *ancestors = [NSMutableArray array];
    for (UIView *v = overlay.superview; v && ancestors.count < 8; v = v.superview) {
        if (v.layer.animationKeys.count) [ancestors addObject:@{ @"class": NSStringFromClass(v.class), @"keys": v.layer.animationKeys }];
    }
    NSLog(@"[TheseusClock] %@ native=%p overlay=%p on=%d nativeKeys=%@ overlayKeys=%@ ancestors=%@",
          event, source, overlay, source.isOn, source.layer.animationKeys, overlay.layer.animationKeys, ancestors);
}
#else
#define NGClockTrace(source, overlay, event) do {} while (0)
#endif
static void NGWithoutAnimation(void (^changes)(void)) {
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        @try { changes(); } @finally { [CATransaction commit]; }
    }];
}
static void NGScheduleSwitchSyncAfter(UISwitch *source, NSTimeInterval delay);

BOOL NGHasMetalLibrary(void) {
    size_t len = 0;
    const uint8_t *bytes = NGEmbeddedMetallibBytes(&len);
    if (bytes && len >= 4) return YES;
    return NGBundleResources() != nil;
}

@interface NGSwitchBinding : NSObject
@property(nonatomic,weak) UISwitch *source;
@property(nonatomic,strong) UIView *overlay;
@property(nonatomic,strong) NSHashTable<UIView *> *unclippedAncestors;
@property(nonatomic,weak) UIView *unclippedParent;
@property(nonatomic) CGFloat originalAlpha;
@property(nonatomic) BOOL originalAccessibility;
@property(nonatomic) BOOL forwarding;
@property(nonatomic) BOOL modifyingNative;
@property(nonatomic) BOOL syncScheduled;
@property(nonatomic) BOOL refreshing;
@property(nonatomic) BOOL refreshScheduled;
@property(nonatomic) BOOL enabledKnown;
@property(nonatomic) BOOL mirroredEnabled;
@property(nonatomic) NSUInteger clockResetVersion;
- (void)commit:(BOOL)value;
@end

// A replay ticket belongs to a table + logical index path, never to a
// reusable cell. The real native valueChanged is still delivered immediately.
@interface NGClockReplayTicket : NSObject
@property(nonatomic,copy) NSIndexPath *path;
@property(nonatomic) BOOL value;
@property(nonatomic) NSInteger rowCount;
@property(nonatomic) NSInteger sectionCount;
@property(nonatomic) CFTimeInterval expires;
@property(nonatomic,weak) NGSwitchBinding *lastBinding;
@property(nonatomic) NSUInteger lastResetVersion;
@property(nonatomic) BOOL scheduled;
@end
@implementation NGClockReplayTicket
@end

static UITableView *NGClockTableForSource(UISwitch *source, UITableViewCell **outCell) {
    UITableViewCell *cell = nil;
    for (UIView *v = source.superview; v; v = v.superview) {
        if (!cell && [v isKindOfClass:UITableViewCell.class]) cell = (UITableViewCell *)v;
        if (cell && [v isKindOfClass:UITableView.class]) {
            if (outCell) *outCell = cell;
            return (UITableView *)v;
        }
    }
    return nil;
}

static NGSwitchBinding *NGClockFindBinding(UIView *view) {
    if ([view isKindOfClass:UISwitch.class]) return objc_getAssociatedObject(view, &kNGBindingKey);
    for (UIView *child in view.subviews) {
        NGSwitchBinding *binding = NGClockFindBinding(child);
        if (binding) return binding;
    }
    return nil;
}

// Called after a cell has been configured and reset. UIKit may not have
// installed its new index path until the current layout transaction finishes.
void NGClockScheduleReplay(UITableView *table) {
    if (!NGIsClock() || !table || !NSThread.isMainThread) return;
    NGClockReplayTicket *ticket = objc_getAssociatedObject(table, &kNGClockReplayKey);
    if (!ticket) return;
    if (CACurrentMediaTime() > ticket.expires) {
        objc_setAssociatedObject(table, &kNGClockReplayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (ticket.scheduled) return;
    ticket.scheduled = YES;
    __weak UITableView *weakTable = table;
    dispatch_async(dispatch_get_main_queue(), ^{
        UITableView *current = weakTable;
        if (!current || objc_getAssociatedObject(current, &kNGClockReplayKey) != ticket) return;
        ticket.scheduled = NO;
        if (CACurrentMediaTime() > ticket.expires || !current.window ||
            current.numberOfSections != ticket.sectionCount ||
            ticket.path.section >= current.numberOfSections ||
            [current numberOfRowsInSection:ticket.path.section] != ticket.rowCount ||
            ticket.path.row >= ticket.rowCount || current.editing) return;
        UITableViewCell *cell = [current cellForRowAtIndexPath:ticket.path];
        Class alarmCellClass = NGAlarmCellClass();
        if (!cell.window || !alarmCellClass || ![cell isKindOfClass:alarmCellClass] ||
            ![current.indexPathsForVisibleRows containsObject:ticket.path] ||
            ![[current indexPathForCell:cell] isEqual:ticket.path]) return;
        NGSwitchBinding *binding = NGClockFindBinding(cell);
        UISwitch *source = binding.source;
        id<NGSwitchComponent> component = (id)binding.overlay;
        if (!binding || !source.window || !source.enabled || !source.userInteractionEnabled ||
            binding.overlay.hidden || !binding.overlay.window ||
            source.isOn != ticket.value || [component isOn] != ticket.value ||
            [component clockTouchActive]) return;
        // If the original animation survived, do nothing. Replay only after
        // an actual reset, or after UIKit installs a different cell at this row.
        if (ticket.lastBinding == binding && ticket.lastResetVersion == binding.clockResetVersion) return;
        ticket.lastBinding = binding;
        ticket.lastResetVersion = binding.clockResetVersion;
        NGClockTrace(source, binding.overlay, @"rowVisualReplay");
        [component replayClockTransition:ticket.value];
    });
}

static UITableView *NGClockBeginReplay(NGSwitchBinding *binding, BOOL value) {
    UITableViewCell *cell = nil;
    UITableView *table = NGClockTableForSource(binding.source, &cell);
    Class alarmCellClass = NGAlarmCellClass();
    if (!table || !alarmCellClass || ![cell isKindOfClass:alarmCellClass]) return nil;
    // Supersede an older tap before validating the new ticket.
    objc_setAssociatedObject(table, &kNGClockReplayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSIndexPath *path = [table indexPathForCell:cell];
    if (!path || table.editing || !table.window || path.section >= table.numberOfSections ||
        ![table.indexPathsForVisibleRows containsObject:path]) return nil;
    NGClockReplayTicket *ticket = [NGClockReplayTicket new];
    ticket.path = path;
    ticket.value = value;
    ticket.sectionCount = table.numberOfSections;
    ticket.rowCount = [table numberOfRowsInSection:path.section];
    ticket.expires = CACurrentMediaTime() + 0.65;
    ticket.lastBinding = binding;
    ticket.lastResetVersion = binding.clockResetVersion;
    objc_setAssociatedObject(table, &kNGClockReplayKey, ticket, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return table;
}

static void NGRestoreUnclippedAncestors(NGSwitchBinding *binding) {
    binding.unclippedParent = nil;
    if (!binding.unclippedAncestors) return;
    for (UIView *view in binding.unclippedAncestors.allObjects) {
        view.clipsToBounds = YES;
    }
    [binding.unclippedAncestors removeAllObjects];
}

static void NGUnclipTightAncestors(UIView *parent, NGSwitchBinding *binding) {
    if (NGIsClock() || !parent || !binding) return;
    if (binding.unclippedParent == parent) {
        for (UIView *view in binding.unclippedAncestors.allObjects) {
            if (view.clipsToBounds) view.clipsToBounds = NO;
        }
        return;
    }
    binding.unclippedParent = parent;
    if (!binding.unclippedAncestors) {
        binding.unclippedAncestors = [NSHashTable weakObjectsHashTable];
    }
    NSHashTable<UIView *> *needed = [NSHashTable weakObjectsHashTable];
    UIView *cursor = parent;
    for (int depth = 0; cursor && depth < 3; depth++, cursor = cursor.superview) {
        if ([cursor isKindOfClass:UIWindow.class] ||
            [cursor isKindOfClass:UIScrollView.class] ||
            [cursor.nextResponder isKindOfClass:UIViewController.class]) {
            break;
        }
        BOOL tight = (cursor.bounds.size.width < 88.0 || cursor.bounds.size.height < 66.0);
        BOOL plainRect = (cursor.layer.cornerRadius <= 0.5 && cursor.layer.mask == nil);
        if (tight && plainRect && (cursor.clipsToBounds || [binding.unclippedAncestors containsObject:cursor])) {
            [needed addObject:cursor];
        }
    }
    for (UIView *oldView in binding.unclippedAncestors.allObjects) {
        if (![needed containsObject:oldView]) {
            oldView.clipsToBounds = YES;
            [binding.unclippedAncestors removeObject:oldView];
        }
    }
    for (UIView *view in needed.allObjects) {
        if (view.clipsToBounds) view.clipsToBounds = NO;
        [binding.unclippedAncestors addObject:view];
    }
}

@implementation NGSwitchBinding
- (void)dealloc {
    for (UIView *view in _unclippedAncestors.allObjects) {
        view.clipsToBounds = YES;
    }
    [_overlay removeFromSuperview];
}
- (void)commit:(BOOL)value {
    UISwitch *source = self.source;
    if (!source || !source.enabled || !source.userInteractionEnabled || self.forwarding || self.overlay.hidden) return;
    if (source.isOn == value) return;
    NGClockTrace(source, self.overlay, @"userCommit");
    void (^commitNativeValue)(void) = ^{
        self.forwarding = YES;
        @try { [source setOn:value animated:NO]; }
        @finally { self.forwarding = NO; }
        [source sendActionsForControlEvents:UIControlEventValueChanged];
    };
    if (NGIsClock()) {
        UITableView *replayTable = NGClockBeginReplay(self, value);
        // Both directions can trigger host list updates during rapid tapping.
        BOOL animationsWereEnabled = [UIView areAnimationsEnabled];
        @try {
            [UIView setAnimationsEnabled:NO];
            NGWithoutAnimation(commitNativeValue);
        } @finally { [UIView setAnimationsEnabled:animationsWereEnabled]; }
        NGClockTrace(source, self.overlay, @"actionReturned");
        NGClockScheduleReplay(replayTable);
    } else {
        commitNativeValue();
    }
    // Reconcile any synchronous rejection or reconfiguration by the host.
    // Clock sync is immediate; other apps retain coalesced asynchronous sync.
    NGScheduleSwitchSync(source);
}
@end

static void NGApplySwitchState(UISwitch *source, NGSwitchBinding *binding) {
    if (binding.forwarding) return;
    id<NGSwitchComponent> component = (id)binding.overlay;
    BOOL displayed = [(id)component isOn];
    BOOL native = source.isOn;
    BOOL enabled = source.enabled;
    BOOL enabledDirty = !binding.enabledKnown || binding.mirroredEnabled != enabled;
    NSString *label = source.accessibilityLabel;
    BOOL labelDirty = binding.overlay.accessibilityLabel != label && ![binding.overlay.accessibilityLabel isEqualToString:label];
    BOOL alphaDirty = binding.overlay.alpha != binding.originalAlpha;
    BOOL clockDirty = NGIsClock() && (source.layer.opacity != 0 || [source.layer animationForKey:@"opacity"] != nil);
    if (displayed == native && !enabledDirty && !labelDirty && !alphaDirty && !clockDirty) return;
    NGWithoutAnimation(^{
        // UIKit's animated flag describes the native control, not a user gesture
        // on our overlay. A same-value refresh must be a strict no-op.
        if (displayed != native) {
            NGClockTrace(source, binding.overlay, @"nativeValueChanged");
            [component setOn:native animated:NO];
            if (NGIsClock()) {
                binding.clockResetVersion++;
                NGClockScheduleReplay(NGClockTableForSource(source, NULL));
            }
        }
        if (enabledDirty) {
            SEL selector = @selector(setControlEnabled:);
            if ([binding.overlay respondsToSelector:selector])
                ((void(*)(id,SEL,BOOL))objc_msgSend)(binding.overlay,selector,enabled);
            binding.enabledKnown = YES;
            binding.mirroredEnabled = enabled;
        }
        if (labelDirty)
            binding.overlay.accessibilityLabel = label;
        if (alphaDirty) binding.overlay.alpha = binding.originalAlpha;
        if (clockDirty) {
            // The sibling overlay owns its visuals; never let a native opacity
            // transition briefly reveal the underlying switch during a list update.
            if (source.layer.opacity != 0) source.layer.opacity = 0;
            if ([source.layer animationForKey:@"opacity"]) [source.layer removeAnimationForKey:@"opacity"];
        }
    });
}

static void NGScheduleSwitchSyncAfter(UISwitch *source, NSTimeInterval delay) {
    if (!NSThread.isMainThread) return;
    NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
    if (!binding || binding.syncScheduled) return;
    binding.syncScheduled = YES;
    __weak UISwitch *weakSource = source;
    __weak NGSwitchBinding *weakBinding = binding;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UISwitch *current = weakSource;
        NGSwitchBinding *expected = weakBinding;
        if (!current || !expected || objc_getAssociatedObject(current, &kNGBindingKey) != expected) return;
        expected.syncScheduled = NO;
        if (expected.forwarding) { NGScheduleSwitchSync(current); return; }
        NGApplySwitchState(current, expected);
    });
}

void NGScheduleSwitchSync(UISwitch *source) {
    if (NGIsQQSwitchHost()) { NGQQSyncSwitch(source); return; }
    if (!NSThread.isMainThread) return;
    if (NGIsClock()) {
        // Clock reconfigures visible cells during the same layout transaction.
        // The native value must be reflected before the cell becomes visible.
        NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
        if (binding && !binding.forwarding) NGApplySwitchState(source, binding);
        return;
    }
    NGScheduleSwitchSyncAfter(source, 0);
}

BOOL NGClockHasSwitchOverlay(UISwitch *source) {
    if (!NGIsClock()) return NO;
    NGSwitchBinding *binding = objc_getAssociatedObject(source,&kNGBindingKey);
    return binding.overlay.superview != nil;
}

void NGRemoveSwitch(UISwitch *source) {
    if (NGIsQQSwitchHost()) { NGQQRemoveSwitch(source); return; }
    [NGBoundSwitches() removeObject:source];
    NGSwitchBinding *binding = objc_getAssociatedObject(source,&kNGBindingKey);
    if (!binding) return;
    NGWithoutAnimation(^{
        NGRestoreUnclippedAncestors(binding);
        [binding.overlay removeFromSuperview];
        objc_setAssociatedObject(source,&kNGBindingKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        source.alpha = binding.originalAlpha;
        source.isAccessibilityElement = binding.originalAccessibility;
    });
}

void NGRemoveAllSwitches(void) {
    if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ NGRemoveAllSwitches(); }); return; }
    if (NGIsQQSwitchHost()) { NGQQRemoveAllSwitches(); return; }
    for (UISwitch *source in NGBoundSwitches().allObjects) NGRemoveSwitch(source);
}

// UIKit can move a view without calling its layoutSubviews (for example,
// center-only changes in a reusable list). Keep the sibling's model geometry
// in sync without touching value, gesture, replay or renderer state.
static void NGApplySwitchGeometry(UISwitch *source, NGSwitchBinding *binding, UIView *parent) {
    CGSize size = CGSizeMake(63,28);
    CGPoint center = [source convertPoint:CGPointMake(CGRectGetMidX(source.bounds),CGRectGetMidY(source.bounds)) toView:parent];
    // convertPoint already includes the affine translation. The sibling will
    // apply that same translation through its transform; do not count it twice.
    // Keep Clock's proven geometry path exactly as before.
    if (!NGIsClock()) {
        center.x -= source.transform.tx;
        center.y -= source.transform.ty;
    }
    CGRect bounds = (CGRect){CGPointZero,size};
    if (!CGRectEqualToRect(binding.overlay.bounds, bounds)) binding.overlay.bounds = bounds;
    if (!CGPointEqualToPoint(binding.overlay.center, center)) binding.overlay.center = center;
    if (!CGAffineTransformEqualToTransform(binding.overlay.transform, source.transform)) binding.overlay.transform = source.transform;
    BOOL hidden = source.hidden || CGRectIsEmpty(source.bounds);
    if (binding.overlay.hidden != hidden) binding.overlay.hidden = hidden;
}

static void NGPerformRefresh(UISwitch *source);

// Never mutate the host's view tree from inside a UIKit layout pass: a
// specifier reload can lay out the same switch many times per turn, and
// inserting or re-framing a sibling there feeds the layout engine back into
// itself. Coalesce to one refresh per runloop turn instead.
static void NGScheduleRefresh(UISwitch *source) {
    NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
    if (!binding || binding.refreshScheduled) return;
    binding.refreshScheduled = YES;
    __weak UISwitch *weakSource = source;
    __weak NGSwitchBinding *weakBinding = binding;
    dispatch_async(dispatch_get_main_queue(), ^{
        NGSwitchBinding *expected = weakBinding;
        if (expected) expected.refreshScheduled = NO;
        UISwitch *current = weakSource;
        if (!current || !expected || objc_getAssociatedObject(current, &kNGBindingKey) != expected) return;
        NGPerformRefresh(current);
    });
}

void NGSyncSwitchGeometry(UISwitch *source) {
    if (NGIsQQSwitchHost()) { NGQQRefreshSwitch(source); return; }
    // Clock already has transaction-specific layout and replay handling.
    // Leave that proven path unchanged in this targeted fix.
    if (!NSThread.isMainThread || NGIsClock() || !NGSwitchEnabled()) return;
    if (!source.window) return;
    NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
    if (!binding) { NGRefreshSwitch(source); return; }
    UIView *parent = source.superview;
    if (parent && binding.overlay && binding.overlay.superview == parent && !binding.refreshing) {
        NGWithoutAnimation(^{ NGApplySwitchGeometry(source, binding, parent); });
        return;
    }
    NGScheduleRefresh(source);
}

void NGRefreshSwitch(UISwitch *source) {
    if (NGIsQQSwitchHost()) { NGQQRefreshSwitch(source); return; }
    if (!NSThread.isMainThread || ![source isKindOfClass:UISwitch.class]) return;
    if (!NGSwitchEnabled()) { NGRemoveSwitch(source); return; }
    if (!source.superview || !source.window) { NGRemoveSwitch(source); return; }
    NGSwitchBinding *binding = objc_getAssociatedObject(source,&kNGBindingKey);
    if (CGRectIsEmpty(source.bounds)) {
        if (binding && binding.overlay) {
            NGWithoutAnimation(^{ binding.overlay.hidden = YES; });
        }
        return;
    }
    BOOL newlyBound = !binding;
    if (!binding) {
        if (!NGHasMetalLibrary()) return; // Do not hide a working native control if resources are missing.
        binding = [NGSwitchBinding new]; binding.source = source;
        binding.originalAlpha = source.alpha; binding.originalAccessibility = source.isAccessibilityElement;
        Class component = NGSwitchComponentClass(); if (!component) return;
        binding.overlay = [[component alloc] initWithFrame:CGRectMake(0,0,63,28)];
        __weak NGSwitchBinding *weak = binding;
        [(id<NGSwitchComponent>)binding.overlay setOnChanged:^(BOOL value) { [weak commit:value]; }];
        binding.overlay.accessibilityIdentifier = @"NGSwitchOverlay";
        binding.overlay.clipsToBounds = NO;
        objc_setAssociatedObject(source,&kNGBindingKey,binding,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [NGBoundSwitches() addObject:source];
    }
    if (!NGIsClock()) {
        // First binding also goes through the coalesced path so nothing is
        // inserted while the host is mid-layout.
        NGScheduleRefresh(source);
        return;
    }
    if (binding.refreshing) return;
    binding.refreshing = YES;
    UIView *parent = source.superview;
    BOOL parentChanged = binding.overlay.superview != parent;
    if (parentChanged && NGIsClock()) {
        binding.clockResetVersion++;
        [(id<NGSwitchComponent>)binding.overlay resetForClockReuse:source.isOn];
    }
    @try {
        NGWithoutAnimation(^{
        if (binding.overlay.superview != parent) { [binding.overlay removeFromSuperview]; [parent insertSubview:binding.overlay aboveSubview:source]; }
        // Preserve the original Theseus 63 x 28 track and Layout defaults.
        NGApplySwitchGeometry(source, binding, parent);
        if (binding.overlay.userInteractionEnabled != source.userInteractionEnabled) binding.overlay.userInteractionEnabled = source.userInteractionEnabled;
        binding.modifyingNative = YES;
        if (source.alpha != 0) source.alpha = 0;
        if (source.isAccessibilityElement) source.isAccessibilityElement = NO;
        binding.modifyingNative = NO;
        if (NGIsClock()) {
            if (source.layer.opacity != 0) source.layer.opacity = 0;
            if ([source.layer animationForKey:@"opacity"]) [source.layer removeAnimationForKey:@"opacity"];
            NGClockTrace(source, binding.overlay, @"layout");
        }
        });
    } @finally { binding.refreshing = NO; binding.modifyingNative = NO; }
    if (newlyBound || (NGIsClock() && parentChanged)) NGApplySwitchState(source, binding);
    else NGScheduleSwitchSync(source);
}

// The deferred, non-Clock half of a refresh. Runs after the host's layout
// transaction has finished, so touching overlay geometry cannot re-enter it.
static void NGPerformRefresh(UISwitch *source) {
    if (!NSThread.isMainThread || !NGSwitchEnabled()) { NGRemoveSwitch(source); return; }
    NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
    if (!binding || binding.refreshing) return;
    if (!source.superview || !source.window || !binding.overlay) { NGRemoveSwitch(source); return; }
    if (CGRectIsEmpty(source.bounds)) {
        NGWithoutAnimation(^{ binding.overlay.hidden = YES; });
        return;
    }
    binding.refreshing = YES;
    UIView *parent = source.superview;
    // Do not call NGPerformRefresh transaction if nothing changed.
    CGSize size = CGSizeMake(63, 28);
    CGPoint center = [source convertPoint:CGPointMake(CGRectGetMidX(source.bounds), CGRectGetMidY(source.bounds)) toView:parent];
    center.x -= source.transform.tx;
    center.y -= source.transform.ty;
    BOOL hidden = source.hidden || CGRectIsEmpty(source.bounds);
    BOOL needsReorder = NO;
    if (binding.overlay.superview == parent) {
        NSArray<UIView *> *siblings = parent.subviews;
        NSUInteger overlayIdx = [siblings indexOfObjectIdenticalTo:binding.overlay];
        NSUInteger sourceIdx = [siblings indexOfObjectIdenticalTo:source];
        needsReorder = (overlayIdx == NSNotFound || sourceIdx == NSNotFound || overlayIdx <= sourceIdx);
    }
    BOOL dirty = binding.overlay.superview != parent ||
                 needsReorder ||
                 !CGRectEqualToRect(binding.overlay.bounds, (CGRect){CGPointZero, size}) ||
                 !CGPointEqualToPoint(binding.overlay.center, center) ||
                 !CGAffineTransformEqualToTransform(binding.overlay.transform, source.transform) ||
                 binding.overlay.hidden != hidden ||
                 binding.overlay.userInteractionEnabled != source.userInteractionEnabled ||
                 source.alpha != 0 || source.isAccessibilityElement;
    if (dirty) {
        @try {
            NGWithoutAnimation(^{
                if (binding.overlay.superview != parent) {
                    [binding.overlay removeFromSuperview];
                    [parent insertSubview:binding.overlay aboveSubview:source];
                } else if (needsReorder) {
                    [parent insertSubview:binding.overlay aboveSubview:source];
                }
                NGUnclipTightAncestors(parent, binding);
                NGApplySwitchGeometry(source, binding, parent);
                if (binding.overlay.userInteractionEnabled != source.userInteractionEnabled) binding.overlay.userInteractionEnabled = source.userInteractionEnabled;
                binding.modifyingNative = YES;
                if (source.alpha != 0) source.alpha = 0;
                if (source.isAccessibilityElement) source.isAccessibilityElement = NO;
                binding.modifyingNative = NO;
            });
        } @finally { binding.refreshing = NO; binding.modifyingNative = NO; }
    } else {
        binding.refreshing = NO;
    }
    NGApplySwitchState(source, binding);
}

BOOL NGHandleSwitchAlpha(UISwitch *source, CGFloat alpha) {
    if (NGIsQQSwitchHost()) return NO;
    if (!NGSwitchEnabled()) return NO;
    NGSwitchBinding *binding = objc_getAssociatedObject(source,&kNGBindingKey);
    if (!binding || binding.modifyingNative) return NO;
    binding.originalAlpha = alpha;
    NGScheduleSwitchSync(source);
    return YES;
}

void NGClockResetAlarmCellForRow(UIView *view) {
    if (!NGIsClock() || !NSThread.isMainThread || !view) return;
    if ([view isKindOfClass:UISwitch.class]) {
        UISwitch *source = (UISwitch *)view;
        NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
        if (binding) {
            id<NGSwitchComponent> component = (id)binding.overlay;
            // Preserve live glass animation when Clock reloads the same cell in-place
            // with the already-committed switch value.
            if (source.isOn == [component isOn]) {
                NGClockTrace(source, binding.overlay, @"cellForRowKeepLive");
                return;
            }
            binding.clockResetVersion++;
            NGWithoutAnimation(^{
                [component resetForClockReuse:source.isOn];
                NGClockTrace(source, binding.overlay, @"cellForRowMismatchReset");
            });
        }
        return;
    }
    for (UIView *child in [view.subviews copy]) NGClockResetAlarmCellForRow(child);
}

// UITableView may reuse the very same UISwitch, superview and binding for
// another alarm. Reset at cell lifecycle boundaries even if isOn is unchanged.
void NGClockResetAlarmCell(UIView *view) {
    if (!NGIsClock() || !NSThread.isMainThread || !view) return;
    if ([view isKindOfClass:UISwitch.class]) {
        UISwitch *source = (UISwitch *)view;
        NGSwitchBinding *binding = objc_getAssociatedObject(source, &kNGBindingKey);
        if (binding) {
            binding.clockResetVersion++;
            NGWithoutAnimation(^{
                [(id<NGSwitchComponent>)binding.overlay resetForClockReuse:source.isOn];
                NGClockTrace(source, binding.overlay, @"cellReuseReset");
            });
        }
        return;
    }
    for (UIView *child in [view.subviews copy]) NGClockResetAlarmCell(child);
}
