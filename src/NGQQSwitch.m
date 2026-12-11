#import "Bridge.h"
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>

BOOL NGIsQQSwitchHost(void) {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.tencent.mqq"];
}

@protocol TSQQVisual <NSObject>
@property(nonatomic,copy) BOOL (^ownerIsCurrent)(void);
- (void)setNativeValue:(BOOL)value;
- (void)refreshAppearance;
- (void)beginNativeTouch:(CGPoint)point;
- (void)moveNativeTouch:(CGPoint)point;
- (void)endNativeTouch:(BOOL)value cancelled:(BOOL)cancelled;
- (void)replayNativeTransition:(BOOL)value;
- (BOOL)isGlassAnimating;
- (BOOL)didCompleteGlassTransition;
- (BOOL)currentNativeValue;
- (void)cancelNativeVisual;
@end

@interface TSQQSavedLayer : NSObject
@property(nonatomic,weak) CALayer *layer;
@property(nonatomic,strong) CALayer *originalMask;
@property(nonatomic,strong) CALayer *mask;
@end
@implementation TSQQSavedLayer @end

@class TSQQBinding;
// A passive observer never recognizes/prevents/cancels a native gesture.
@interface TSQQTouchObserver : UIGestureRecognizer
@property(nonatomic,weak) TSQQBinding *binding;
@end

@interface TSQQReplayTicket : NSObject
@property(nonatomic,copy) NSIndexPath *path;
@property(nonatomic) BOOL fromValue;
@property(nonatomic) BOOL hasTargetValue;
@property(nonatomic) BOOL value;
@property(nonatomic) CFTimeInterval expires;
@property(nonatomic,weak) TSQQBinding *lastBinding;
@property(nonatomic) NSUInteger lastResetVersion;
@property(nonatomic) BOOL hasReplayed;
@property(nonatomic) BOOL scheduled;
@end
@implementation TSQQReplayTicket @end

@interface TSQQBinding : NSObject
@property(nonatomic,weak) UISwitch *source;
@property(nonatomic,strong) UIView<TSQQVisual> *visual;
@property(nonatomic,strong) TSQQTouchObserver *observer;
@property(nonatomic,strong) NSMutableArray<TSQQSavedLayer *> *layers;
@property(nonatomic,strong) NSHashTable<UIView *> *unclippedAncestors;
@property(nonatomic,weak) UIView *unclippedParent;
@property(nonatomic,weak) UIView *parent;
@property(nonatomic,weak) UIView *cell;
@property(nonatomic,weak) UIView *list;
@property(nonatomic,copy) NSIndexPath *path;
@property(nonatomic) BOOL clips;
@property(nonatomic) BOOL refreshing;
@property(nonatomic) BOOL touching;
@property(nonatomic) BOOL ending;
@property(nonatomic) BOOL endingCancelled;
@property(nonatomic) BOOL preTouchValue;
@property(nonatomic) CFTimeInterval lastInteractionTime;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) NSUInteger resetVersion;
- (BOOL)ownerIsCurrent;
- (void)begin:(CGPoint)point;
- (void)move:(CGPoint)point;
- (void)finish:(BOOL)cancelled;
- (void)completeEnding;
- (void)valueChanged:(UISwitch *)source;
@end

static char kTSQQBinding;
static char kNGQQReplayKey;
static void NGQQRestoreUnclippedAncestors(TSQQBinding *binding);
static void NGQQUnclipTightAncestors(UIView *parent, TSQQBinding *binding);
static void NGQQIdentity(UISwitch *source, UIView **cellOut, UIView **listOut, NSIndexPath **pathOut);
static BOOL TSQQVisualAlive(UISwitch *source);
static BOOL NGQQCanBeginInteraction(UISwitch *source);
static void NGQQArmPendingReplay(TSQQBinding *binding, BOOL fromValue);
static void NGQQArmReplay(TSQQBinding *binding, BOOL value);
static void NGQQRunScheduledListReplay(UIView *list, TSQQReplayTicket *ticket, NSInteger remainingRetries);
static void NGQQScheduleListReplay(UIView *list);
static BOOL NGQQTryReplayForBinding(TSQQBinding *binding, UIView *list, NSIndexPath *path);
static UISwitch *NGQQFindSwitchInView(UIView *view);

static NSHashTable<UISwitch *> *NGQQSources(void) {
    static NSHashTable *sources; static dispatch_once_t once;
    dispatch_once(&once, ^{ sources = [NSHashTable weakObjectsHashTable]; });
    return sources;
}

static void NGQQIdentity(UISwitch *source, UIView **cellOut, UIView **listOut, NSIndexPath **pathOut) {
    UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
    for (UIView *view = source.superview; view; view = view.superview) {
        if (!cell && ([view isKindOfClass:UITableViewCell.class] || [view isKindOfClass:UICollectionViewCell.class])) cell = view;
        if ([view isKindOfClass:UITableView.class] && [cell isKindOfClass:UITableViewCell.class]) {
            list = view; path = [(UITableView *)view indexPathForCell:(id)cell]; break;
        }
        if ([view isKindOfClass:UICollectionView.class] && [cell isKindOfClass:UICollectionViewCell.class]) {
            list = view; path = [(UICollectionView *)view indexPathForCell:(id)cell]; break;
        }
    }
    if (cellOut) *cellOut = cell; if (listOut) *listOut = list; if (pathOut) *pathOut = path;
}

static BOOL TSQQVisualAlive(UISwitch *source) {
    if (!source.window) return NO;
    for (UIView *view = source; view; view = view.superview)
        if (view.hidden || view.alpha <= 0.01) return NO;
    return YES;
}

static BOOL NGQQCanBeginInteraction(UISwitch *source) {
    return source.enabled && source.userInteractionEnabled && TSQQVisualAlive(source);
}

static UISwitch *NGQQFindSwitchInView(UIView *view) {
    if (!view) return nil;
    if ([view isKindOfClass:UISwitch.class]) return (UISwitch *)view;
    for (UIView *child in view.subviews) {
        UISwitch *found = NGQQFindSwitchInView(child);
        if (found) return found;
    }
    return nil;
}

static void NGQQArmPendingReplay(TSQQBinding *binding, BOOL fromValue) {
    if (!binding) return;
    UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
    if (binding.source) NGQQIdentity(binding.source, &cell, &list, &path);
    if (!list) list = binding.list;
    if (!path) path = binding.path;
    if (!list || !path) return;
    TSQQReplayTicket *existing = objc_getAssociatedObject(list, &kNGQQReplayKey);
    if (existing && CACurrentMediaTime() <= existing.expires &&
        [existing.path isEqual:path] && existing.lastBinding == binding &&
        existing.fromValue == fromValue && existing.hasTargetValue &&
        existing.lastResetVersion == binding.resetVersion) {
        return;
    }
    TSQQReplayTicket *ticket = [TSQQReplayTicket new];
    ticket.path = path;
    ticket.fromValue = fromValue;
    BOOL flipped = (binding.source != nil && binding.source.isOn != fromValue);
    ticket.hasTargetValue = flipped;
    ticket.value = flipped ? binding.source.isOn : !fromValue;
    ticket.expires = CACurrentMediaTime() + 0.75;
    ticket.lastBinding = binding;
    ticket.lastResetVersion = binding.resetVersion;
    ticket.hasReplayed = NO;
    objc_setAssociatedObject(list, &kNGQQReplayKey, ticket, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void NGQQArmReplay(TSQQBinding *binding, BOOL value) {
    if (!binding) return;
    UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
    if (binding.source) NGQQIdentity(binding.source, &cell, &list, &path);
    if (!list) list = binding.list;
    if (!path) path = binding.path;
    if (!list || !path) return;
    TSQQReplayTicket *existing = objc_getAssociatedObject(list, &kNGQQReplayKey);
    if (existing && CACurrentMediaTime() <= existing.expires &&
        [existing.path isEqual:path] && existing.lastBinding == binding &&
        existing.hasReplayed && existing.hasTargetValue && existing.value == value &&
        existing.lastResetVersion == binding.resetVersion) {
        return;
    }
    TSQQReplayTicket *ticket = [TSQQReplayTicket new];
    ticket.path = path;
    ticket.fromValue = !value;
    ticket.hasTargetValue = YES;
    ticket.value = value;
    ticket.expires = CACurrentMediaTime() + 0.75;
    ticket.lastBinding = binding;
    ticket.lastResetVersion = binding.resetVersion;
    ticket.hasReplayed = NO;
    objc_setAssociatedObject(list, &kNGQQReplayKey, ticket, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL NGQQTryReplayForBinding(TSQQBinding *binding, UIView *list, NSIndexPath *path) {
    if (!binding || !list || !path) return NO;
    TSQQReplayTicket *ticket = objc_getAssociatedObject(list, &kNGQQReplayKey);
    if (!ticket) return NO;
    if (CACurrentMediaTime() > ticket.expires) {
        objc_setAssociatedObject(list, &kNGQQReplayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }
    if (![ticket.path isEqual:path]) return NO;
    UISwitch *source = binding.source;
    if (!source || !source.window || source.hidden || !source.enabled) return NO;
    if (binding.touching || binding.ending) return NO;
    if (!ticket.hasTargetValue) {
        if (source.isOn == ticket.fromValue) return NO;
        ticket.value = source.isOn;
        ticket.hasTargetValue = YES;
    } else if (source.isOn != ticket.value) {
        return NO;
    }
    if (ticket.lastBinding == binding) {
        if ([binding.visual isGlassAnimating]) return YES;
        // Natural or replayed glass already landed cleanly on this binding.
        if ([binding.visual didCompleteGlassTransition] &&
            [binding.visual currentNativeValue] == ticket.value) {
            return NO;
        }
        // Avoid re-triggering if this same untouched binding already ran a replay.
        if (ticket.hasReplayed && ticket.lastResetVersion == binding.resetVersion) {
            return NO;
        }
    }
    if (ticket.hasReplayed && ticket.lastBinding == binding &&
        ticket.lastResetVersion == binding.resetVersion) {
        return NO;
    }
    ticket.lastBinding = binding;
    ticket.lastResetVersion = binding.resetVersion;
    ticket.hasReplayed = YES;
    [binding.visual replayNativeTransition:ticket.value];
    return YES;
}

static void NGQQRunScheduledListReplay(UIView *list, TSQQReplayTicket *ticket, NSInteger remainingRetries) {
    if (!list || !ticket || objc_getAssociatedObject(list, &kNGQQReplayKey) != ticket) return;
    if (CACurrentMediaTime() > ticket.expires || !list.window) {
        ticket.scheduled = NO;
        return;
    }
    UIView *cell = nil;
    if ([list isKindOfClass:UITableView.class]) {
        UITableView *table = (UITableView *)list;
        if (!table.editing && ticket.path.section < table.numberOfSections &&
            ticket.path.row < [table numberOfRowsInSection:ticket.path.section]) {
            cell = [table cellForRowAtIndexPath:ticket.path];
        }
    } else if ([list isKindOfClass:UICollectionView.class]) {
        UICollectionView *collection = (UICollectionView *)list;
        if (ticket.path.section < collection.numberOfSections &&
            ticket.path.item < [collection numberOfItemsInSection:ticket.path.section]) {
            cell = [collection cellForItemAtIndexPath:ticket.path];
        }
    }
    BOOL handled = NO;
    if (cell && cell.window) {
        UISwitch *sw = NGQQFindSwitchInView(cell);
        if (sw && sw.window) {
            TSQQBinding *binding = objc_getAssociatedObject(sw, &kTSQQBinding);
            if (!binding) {
                NGQQRefreshSwitch(sw);
                binding = objc_getAssociatedObject(sw, &kTSQQBinding);
            }
            if (binding) {
                handled = NGQQTryReplayForBinding(binding, list, ticket.path);
                if (!handled && ticket.lastBinding == binding &&
                    ticket.hasTargetValue && sw.isOn == ticket.value &&
                    ([binding.visual didCompleteGlassTransition] ||
                     (ticket.hasReplayed && ticket.lastResetVersion == binding.resetVersion))) {
                    handled = YES;
                }
            }
        }
    }
    if (handled || remainingRetries <= 0) {
        ticket.scheduled = NO;
        return;
    }
    NSTimeInterval delay = (remainingRetries == 2) ? 0.03 : 0.05;
    __weak UIView *weakList = list;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NGQQRunScheduledListReplay(weakList, ticket, remainingRetries - 1);
    });
}

static void NGQQScheduleListReplay(UIView *list) {
    if (!list || !NSThread.isMainThread) return;
    TSQQReplayTicket *ticket = objc_getAssociatedObject(list, &kNGQQReplayKey);
    if (!ticket) return;
    if (CACurrentMediaTime() > ticket.expires) {
        objc_setAssociatedObject(list, &kNGQQReplayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (ticket.scheduled) return;
    ticket.scheduled = YES;
    __weak UIView *weakList = list;
    dispatch_async(dispatch_get_main_queue(), ^{
        NGQQRunScheduledListReplay(weakList, ticket, 2);
    });
}

static void NGQQRestoreUnclippedAncestors(TSQQBinding *binding) {
    binding.unclippedParent = nil;
    if (!binding.unclippedAncestors) return;
    for (UIView *view in binding.unclippedAncestors.allObjects) {
        view.clipsToBounds = YES;
    }
    [binding.unclippedAncestors removeAllObjects];
}

static void NGQQUnclipTightAncestors(UIView *parent, TSQQBinding *binding) {
    if (!parent || !binding) return;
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
    for (int depth = 0; cursor && depth < 5; depth++, cursor = cursor.superview) {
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

static void NGQQSuppressNative(TSQQBinding *binding) {
    UISwitch *source = binding.source;
    CALayer *sourceLayer = source.layer;
    CALayer *visualLayer = binding.visual.layer;
    if (visualLayer.mask != nil) visualLayer.mask = nil;
    if (binding.visual.alpha != 1.0) binding.visual.alpha = 1.0;
    NSMutableArray<TSQQSavedLayer *> *savedLayers = binding.layers;
    for (NSInteger idx = (NSInteger)savedLayers.count - 1; idx >= 0; idx--) {
        TSQQSavedLayer *saved = savedLayers[(NSUInteger)idx];
        CALayer *layer = saved.layer;
        if (!layer || layer.superlayer != sourceLayer) {
            if (layer.mask == saved.mask) layer.mask = saved.originalMask;
            [savedLayers removeObjectAtIndex:(NSUInteger)idx];
        }
    }
    NSArray<CALayer *> *sublayers = sourceLayer.sublayers;
    for (CALayer *layer in sublayers) {
        if (layer == visualLayer) continue;
        TSQQSavedLayer *saved = nil;
        for (TSQQSavedLayer *item in savedLayers) if (item.layer == layer) { saved = item; break; }
        if (!saved) {
            saved = [TSQQSavedLayer new]; saved.layer = layer; saved.mask = [CALayer layer];
            [savedLayers addObject:saved];
        }
        if (layer.mask != saved.mask) { saved.originalMask = layer.mask; layer.mask = saved.mask; }
    }
}

@implementation TSQQBinding
- (BOOL)ownerIsCurrent {
    UISwitch *source = self.source;
    if (!source || objc_getAssociatedObject(source, &kTSQQBinding) != self ||
        self.visual.superview != source || !TSQQVisualAlive(source)) return NO;
    UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
    NGQQIdentity(source, &cell, &list, &path);
    if (cell != self.cell || list != self.list) return NO;
    // Allow transient nil indexPath while QQ reloads the row mid-animation.
    if (!path || !self.path) return YES;
    return [path isEqual:self.path];
}
- (void)begin:(CGPoint)point {
    if (!self.source || !NGQQCanBeginInteraction(self.source) || ![self ownerIsCurrent]) return;
    // The previous native lift may still be queued when the next touch arrives.
    // Finish it with the authoritative value before starting a new visual press.
    [self completeEnding];
    self.preTouchValue = self.source.isOn;
    self.lastInteractionTime = CACurrentMediaTime();
    self.touching = YES; self.ending = NO; self.generation++;
    [self.visual setNativeValue:self.source.isOn];
    [self.visual beginNativeTouch:[self.source convertPoint:point toView:self.visual]];
}
- (void)move:(CGPoint)point {
    if (!self.touching || ![self ownerIsCurrent]) return;
    [self.visual moveNativeTouch:[self.source convertPoint:point toView:self.visual]];
}
- (void)finish:(BOOL)cancelled {
    if (!self.touching) return;
    self.lastInteractionTime = CACurrentMediaTime();
    self.touching = NO; self.ending = YES; self.endingCancelled = cancelled;
    // Always arm BEFORE native UISwitch fires QQ's synchronous valueChanged/reloadData,
    // even when touchesCancelled: fires because UISwitch's internal tap gesture claimed
    // the touch. Genuine cancellations keep source.isOn == fromValue and never replay.
    NGQQArmPendingReplay(self, self.preTouchValue);
    NSUInteger generation = self.generation;
    // Native UISwitch and QQ callbacks finish first. Never invert/set/send a value.
    __weak TSQQBinding *weak = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        TSQQBinding *binding = weak;
        if (!binding || binding.generation != generation || !binding.ending) return;
        [binding completeEnding];
    });
}
- (void)completeEnding {
    if (!self.ending) return;
    self.ending = NO;
    BOOL currentVal = self.source ? self.source.isOn : self.preTouchValue;
    BOOL flipped = (self.source != nil && currentVal != self.preTouchValue);
    // If native UISwitch actually flipped its value, touchesCancelled: was only
    // UIKit handoff to UISwitch's internal recognizer, never a real cancellation.
    BOOL effectiveCancelled = self.endingCancelled && !flipped;
    if (!effectiveCancelled && flipped) {
        NGQQArmReplay(self, currentVal);
    }
    if (![self ownerIsCurrent]) {
        self.resetVersion++;
        [self.visual cancelNativeVisual];
        if (!effectiveCancelled) {
            NGQQScheduleListReplay(self.list);
        }
        return;
    }
    [self.visual endNativeTouch:currentVal cancelled:effectiveCancelled];
    if (!effectiveCancelled && flipped) {
        NGQQScheduleListReplay(self.list);
    }
}
- (void)valueChanged:(UISwitch *)source {
    if (source != self.source || ![self ownerIsCurrent]) return;
    BOOL val = source.isOn;
    CFTimeInterval now = CACurrentMediaTime();
    if (self.touching || self.ending || (now - self.lastInteractionTime) < 0.65) {
        NGQQArmReplay(self, val);
        if (!self.touching && !self.ending) {
            BOOL alreadyDone = ([self.visual didCompleteGlassTransition] &&
                                [self.visual currentNativeValue] == val);
            if (![self.visual isGlassAnimating] && !alreadyDone) {
                [self.visual replayNativeTransition:val];
            }
            NGQQScheduleListReplay(self.list);
        }
        return;
    }
    [self.visual setNativeValue:val];
}
- (void)dealloc {
    for (UIView *view in _unclippedAncestors.allObjects) {
        view.clipsToBounds = YES;
    }
    [_visual removeFromSuperview];
}
@end

@implementation TSQQTouchObserver
- (BOOL)canPreventGestureRecognizer:(__unused UIGestureRecognizer *)other { return NO; }
- (BOOL)canBePreventedByGestureRecognizer:(__unused UIGestureRecognizer *)other { return NO; }
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(__unused UIEvent *)event {
    if (touches.count != 1) { [self.binding finish:YES]; self.state = UIGestureRecognizerStateFailed; return; }
    [self.binding begin:[touches.anyObject locationInView:self.view]];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(__unused UIEvent *)event {
    [self.binding move:[touches.anyObject locationInView:self.view]];
}
- (void)touchesEnded:(__unused NSSet<UITouch *> *)touches withEvent:(__unused UIEvent *)event {
    [self.binding finish:NO]; self.state = UIGestureRecognizerStateFailed;
}
- (void)touchesCancelled:(__unused NSSet<UITouch *> *)touches withEvent:(__unused UIEvent *)event {
    [self.binding finish:YES]; self.state = UIGestureRecognizerStateFailed;
}
@end

void NGQQRemoveSwitch(UISwitch *source) {
    TSQQBinding *binding = objc_getAssociatedObject(source, &kTSQQBinding);
    if (!binding || binding.refreshing) return;
    UIView *list = binding.list;
    if (binding.touching || binding.ending) {
        NGQQArmPendingReplay(binding, binding.preTouchValue);
    }
    binding.refreshing = YES; binding.generation++; binding.touching = NO; binding.ending = NO;
    [binding.visual cancelNativeVisual];
    [source removeTarget:binding action:@selector(valueChanged:) forControlEvents:UIControlEventValueChanged];
    [source removeGestureRecognizer:binding.observer];
    [binding.visual removeFromSuperview];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    NGQQRestoreUnclippedAncestors(binding);
    for (TSQQSavedLayer *saved in binding.layers)
        if (saved.layer.mask == saved.mask) saved.layer.mask = saved.originalMask;
    if (!source.clipsToBounds) source.clipsToBounds = binding.clips;
    [CATransaction commit];
    [NGQQSources() removeObject:source];
    objc_setAssociatedObject(source, &kTSQQBinding, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (list) NGQQScheduleListReplay(list);
}

void NGQQRemoveAllSwitches(void) {
    for (UISwitch *source in NGQQSources().allObjects) NGQQRemoveSwitch(source);
}

void NGQQSyncSwitchGeometry(UISwitch *source) {
    if (!NGIsQQSwitchHost() || !NSThread.isMainThread) return;
    if (!NGSwitchEnabled()) { NGQQRemoveSwitch(source); return; }
    TSQQBinding *binding = objc_getAssociatedObject(source, &kTSQQBinding);
    if (!binding || binding.refreshing || !source.window || binding.visual.superview != source) {
        NGQQRefreshSwitch(source);
        return;
    }
    CGRect targetBounds = CGRectMake(0, 0, 63, 28);
    CGPoint targetCenter = CGPointMake(CGRectGetMidX(source.bounds), CGRectGetMidY(source.bounds));
    BOOL targetHidden = source.hidden || CGRectIsEmpty(source.bounds);
    BOOL needsFront = (source.subviews.lastObject != binding.visual);
    BOOL dirty = needsFront ||
                 binding.visual.layer.mask != nil ||
                 binding.visual.alpha != 1.0 ||
                 !CGAffineTransformIsIdentity(binding.visual.transform) ||
                 !CGRectEqualToRect(binding.visual.bounds, targetBounds) ||
                 !CGPointEqualToPoint(binding.visual.center, targetCenter) ||
                 binding.visual.hidden != targetHidden;
    if (!dirty) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    if (needsFront) [source bringSubviewToFront:binding.visual];
    if (binding.visual.layer.mask != nil) binding.visual.layer.mask = nil;
    if (binding.visual.alpha != 1.0) binding.visual.alpha = 1.0;
    if (!CGAffineTransformIsIdentity(binding.visual.transform)) binding.visual.transform = CGAffineTransformIdentity;
    if (!CGRectEqualToRect(binding.visual.bounds, targetBounds)) binding.visual.bounds = targetBounds;
    if (!CGPointEqualToPoint(binding.visual.center, targetCenter)) binding.visual.center = targetCenter;
    if (binding.visual.hidden != targetHidden) binding.visual.hidden = targetHidden;
    [CATransaction commit];
}

void NGQQRefreshSwitch(UISwitch *source) {
    if (!NGIsQQSwitchHost() || !NSThread.isMainThread) return;
    if (!NGSwitchEnabled() || !source.superview || !source.window || CGRectIsEmpty(source.bounds)) {
        NGQQRemoveSwitch(source); return;
    }
    TSQQBinding *binding = objc_getAssociatedObject(source, &kTSQQBinding);
    if (binding.refreshing) return;
    if (!binding) {
        if (!NGHasMetalLibrary()) return;
        static Class qqSwitchClass;
        if (!qqSwitchClass) qqSwitchClass = NSClassFromString(@"TSQQTheseusSwitch");
        Class cls = qqSwitchClass; if (!cls) return;
        binding = [TSQQBinding new]; binding.source = source;
        binding.clips = source.clipsToBounds; binding.layers = [NSMutableArray array];
        binding.visual = [[cls alloc] initWithFrame:CGRectMake(0,0,63,28)];
        if (!binding.visual) return;
        binding.visual.userInteractionEnabled = NO;
        binding.visual.accessibilityElementsHidden = YES;
        __weak TSQQBinding *weak = binding;
        binding.visual.ownerIsCurrent = ^BOOL { return [weak ownerIsCurrent]; };
        binding.observer = [[TSQQTouchObserver alloc] initWithTarget:nil action:NULL];
        binding.observer.binding = binding;
        binding.observer.cancelsTouchesInView = NO;
        binding.observer.delaysTouchesBegan = NO; binding.observer.delaysTouchesEnded = NO;
        objc_setAssociatedObject(source, &kTSQQBinding, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [NGQQSources() addObject:source];
        [source addGestureRecognizer:binding.observer];
        [source addTarget:binding action:@selector(valueChanged:) forControlEvents:UIControlEventValueChanged];
    }
    binding.refreshing = YES;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    @try {
        UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
        NGQQIdentity(source, &cell, &list, &path);
        BOOL pathChanged = (path != nil && binding.path != nil && ![path isEqual:binding.path]);
        BOOL identityChanged = (binding.cell != cell) || (binding.list != list) || pathChanged || (binding.parent == nil);
        if (identityChanged) {
            binding.generation++; binding.resetVersion++; binding.touching = NO; binding.ending = NO;
            [binding.visual cancelNativeVisual];
            binding.parent = source.superview; binding.cell = cell; binding.list = list; binding.path = path;
        } else {
            if (binding.parent != source.superview) binding.parent = source.superview;
            if (path && !binding.path) binding.path = path;
        }
        if (binding.visual.superview != source) [source addSubview:binding.visual];
        else if (source.subviews.lastObject != binding.visual) [source bringSubviewToFront:binding.visual];
        if (source.clipsToBounds) source.clipsToBounds = NO;
        NGQQUnclipTightAncestors(source.superview, binding);
        if (!CGAffineTransformIsIdentity(binding.visual.transform)) binding.visual.transform = CGAffineTransformIdentity;
        CGRect targetBounds = CGRectMake(0,0,63,28);
        if (!CGRectEqualToRect(binding.visual.bounds, targetBounds)) binding.visual.bounds = targetBounds;
        CGPoint targetCenter = CGPointMake(CGRectGetMidX(source.bounds),CGRectGetMidY(source.bounds));
        if (!CGPointEqualToPoint(binding.visual.center, targetCenter)) binding.visual.center = targetCenter;
        BOOL targetHidden = source.hidden || CGRectIsEmpty(source.bounds);
        if (binding.visual.hidden != targetHidden) binding.visual.hidden = targetHidden;
        NGQQSuppressNative(binding);
        [binding.visual refreshAppearance];
        if (!TSQQVisualAlive(source)) {
            binding.generation++; binding.resetVersion++; binding.touching = NO; binding.ending = NO;
            [binding.visual cancelNativeVisual];
            [binding.visual setNativeValue:source.isOn];
        } else {
            BOOL replayed = NGQQTryReplayForBinding(binding, list, path);
            if (!replayed && !binding.touching && !binding.ending) {
                BOOL sameTargetAnimating = ([binding.visual isGlassAnimating] &&
                                            [binding.visual currentNativeValue] == source.isOn);
                BOOL alreadyCompleted = ([binding.visual didCompleteGlassTransition] &&
                                         [binding.visual currentNativeValue] == source.isOn);
                if (sameTargetAnimating) {
                    // Never disturb an in-flight glass animation heading to the same value.
                } else if ((CACurrentMediaTime() - binding.lastInteractionTime) < 0.65 &&
                    source.isOn != binding.preTouchValue &&
                    ![binding.visual isGlassAnimating] &&
                    !alreadyCompleted) {
                    binding.preTouchValue = source.isOn;
                    NGQQArmReplay(binding, source.isOn);
                    [binding.visual replayNativeTransition:source.isOn];
                    replayed = YES;
                } else {
                    [binding.visual setNativeValue:source.isOn];
                }
            }
            if (list && !path) {
                NGQQScheduleListReplay(list);
            }
        }
    } @finally { [CATransaction commit]; binding.refreshing = NO; }
}

void NGQQSyncSwitch(UISwitch *source) {
    if (!NSThread.isMainThread) return;
    TSQQBinding *binding = objc_getAssociatedObject(source, &kTSQQBinding);
    if (binding.refreshing) return;
    NGQQRefreshSwitch(source);
}
