#import "Bridge.h"
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

BOOL NGIsQQSwitchHost(void) {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.tencent.mqq"];
}

@protocol TSQQVisual <NSObject>
@property(nonatomic,copy) BOOL (^ownerIsCurrent)(void);
@property(nonatomic,copy) void (^onVisualInterrupted)(void);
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
@property(nonatomic,weak) UIView *list;
@property(nonatomic,weak) UIWindow *window;
@property(nonatomic) CGPoint screenCenter;
@property(nonatomic) BOOL hasScreenCenter;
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
@property(nonatomic,weak) UIWindow *window;
@property(nonatomic,copy) NSIndexPath *path;
@property(nonatomic) CGPoint lastScreenCenter;
@property(nonatomic) BOOL hasLastScreenCenter;
@property(nonatomic) BOOL clips;
@property(nonatomic) BOOL refreshing;
@property(nonatomic) BOOL touching;
@property(nonatomic) BOOL ending;
@property(nonatomic) BOOL endingCancelled;
@property(nonatomic) BOOL preTouchValue;
@property(nonatomic) CFTimeInterval attachedTime;
@property(nonatomic) CFTimeInterval lastInteractionTime;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) NSUInteger resetVersion;
@property(nonatomic) NSUInteger detachToken;
- (BOOL)ownerIsCurrent;
- (void)begin:(CGPoint)point;
- (void)move:(CGPoint)point;
- (void)finish:(BOOL)cancelled;
- (void)completeEnding;
- (void)valueChanged:(UISwitch *)source;
@end

static char kTSQQBinding;
static char kNGQQReplayKey;
static char kNGQQWindowReplayKey;

static NSHashTable<UISwitch *> *NGQQSources(void);
static void NGQQRestoreUnclippedAncestors(TSQQBinding *binding);
static void NGQQUnclipTightAncestors(UIView *parent, TSQQBinding *binding);
static void NGQQIdentity(UISwitch *source, UIView **cellOut, UIView **listOut, NSIndexPath **pathOut);
static BOOL TSQQVisualAlive(UISwitch *source);
static BOOL NGQQCanBeginInteraction(UISwitch *source);
static BOOL NGQQIsScrolling(UIView *view);
static BOOL NGQQComputeScreenCenter(UISwitch *source, CGPoint *outCenter);
static UISwitch *NGQQFindSwitchInView(UIView *view);
static void NGQQStoreTicket(TSQQReplayTicket *ticket, UIView *list, UIWindow *window);
static TSQQReplayTicket *NGQQLookupTicket(UIView *list, UIWindow *window);
static BOOL NGQQTicketMatches(TSQQReplayTicket *ticket, UISwitch *source, UIView *list, NSIndexPath *path);
static void NGQQArmPendingReplay(TSQQBinding *binding, BOOL fromValue);
static void NGQQArmReplay(TSQQBinding *binding, BOOL value);
static BOOL NGQQTryReplayForBinding(TSQQBinding *binding, UIView *list, NSIndexPath *path);
static UISwitch *NGQQFindSwitchForTicket(TSQQReplayTicket *ticket);
static void NGQQRunScheduledReplay(TSQQReplayTicket *ticket, NSInteger stepIndex);
static void NGQQScheduleReplayForHost(UIView *list, UIWindow *window);
static void NGQQSuppressNative(TSQQBinding *binding);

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

static BOOL NGQQIsScrolling(UIView *view) {
    for (UIView *cursor = view.superview; cursor; cursor = cursor.superview) {
        if ([cursor isKindOfClass:UIScrollView.class]) {
            UIScrollView *scroll = (UIScrollView *)cursor;
            if (scroll.dragging || scroll.decelerating) return YES;
        }
    }
    return NO;
}

static BOOL NGQQComputeScreenCenter(UISwitch *source, CGPoint *outCenter) {
    if (!source || !source.window || CGRectIsEmpty(source.bounds)) return NO;
    CGPoint mid = CGPointMake(CGRectGetMidX(source.bounds), CGRectGetMidY(source.bounds));
    CGPoint pt = [source convertPoint:mid toView:source.window];
    if (!isfinite(pt.x) || !isfinite(pt.y)) return NO;
    if (outCenter) *outCenter = pt;
    return YES;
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

static void NGQQStoreTicket(TSQQReplayTicket *ticket, UIView *list, UIWindow *window) {
    if (list) objc_setAssociatedObject(list, &kNGQQReplayKey, ticket, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (window) objc_setAssociatedObject(window, &kNGQQWindowReplayKey, ticket, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static TSQQReplayTicket *NGQQLookupTicket(UIView *list, UIWindow *window) {
    TSQQReplayTicket *ticket = list ? objc_getAssociatedObject(list, &kNGQQReplayKey) : nil;
    if (ticket) {
        if (CACurrentMediaTime() > ticket.expires) {
            objc_setAssociatedObject(list, &kNGQQReplayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ticket = nil;
        } else {
            return ticket;
        }
    }
    if (window) {
        ticket = objc_getAssociatedObject(window, &kNGQQWindowReplayKey);
        if (ticket && CACurrentMediaTime() > ticket.expires) {
            objc_setAssociatedObject(window, &kNGQQWindowReplayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ticket = nil;
        }
    }
    return ticket;
}

static BOOL NGQQTicketMatches(TSQQReplayTicket *ticket, UISwitch *source, UIView *list, NSIndexPath *path) {
    if (!ticket || !source) return NO;
    if (ticket.list && list && ticket.list == list && ticket.path && path) {
        return [ticket.path isEqual:path];
    }
    // Fallback to window-space center matching when list or indexPath is unavailable
    // (non-table containers, or first layout pass of a reloaded cell before indexPathForCell: resolves).
    if (!source.window || !ticket.window || ticket.window != source.window || !ticket.hasScreenCenter) return NO;
    if (NGQQIsScrolling(source)) return NO;
    CGPoint pt = CGPointZero;
    if (!NGQQComputeScreenCenter(source, &pt)) return NO;
    return fabs(pt.x - ticket.screenCenter.x) <= 28.0 && fabs(pt.y - ticket.screenCenter.y) <= 28.0;
}

static void NGQQArmPendingReplay(TSQQBinding *binding, BOOL fromValue) {
    if (!binding) return;
    UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
    if (binding.source) NGQQIdentity(binding.source, &cell, &list, &path);
    if (!list) list = binding.list;
    if (!path) path = binding.path;
    UIWindow *window = binding.source.window ?: binding.window;
    CGPoint center = CGPointZero;
    BOOL hasCenter = NGQQComputeScreenCenter(binding.source, &center);
    if (!hasCenter && binding.hasLastScreenCenter) {
        center = binding.lastScreenCenter;
        hasCenter = YES;
    }
    if ((!list || !path) && (!window || !hasCenter)) return;

    TSQQReplayTicket *existing = NGQQLookupTicket(list, window);
    if (existing && existing.lastBinding == binding && existing.fromValue == fromValue &&
        existing.hasTargetValue && existing.lastResetVersion == binding.resetVersion &&
        [binding.visual isGlassAnimating]) {
        return;
    }

    TSQQReplayTicket *ticket = [TSQQReplayTicket new];
    ticket.path = path;
    ticket.list = list;
    ticket.window = window;
    ticket.screenCenter = center;
    ticket.hasScreenCenter = hasCenter;
    ticket.fromValue = fromValue;
    BOOL flipped = (binding.source != nil && binding.source.isOn != fromValue);
    ticket.hasTargetValue = flipped;
    ticket.value = flipped ? binding.source.isOn : !fromValue;
    ticket.expires = CACurrentMediaTime() + 0.85;
    ticket.lastBinding = binding;
    ticket.lastResetVersion = binding.resetVersion;
    ticket.hasReplayed = NO;
    NGQQStoreTicket(ticket, list, window);
}

static void NGQQArmReplay(TSQQBinding *binding, BOOL value) {
    if (!binding) return;
    UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
    if (binding.source) NGQQIdentity(binding.source, &cell, &list, &path);
    if (!list) list = binding.list;
    if (!path) path = binding.path;
    UIWindow *window = binding.source.window ?: binding.window;
    CGPoint center = CGPointZero;
    BOOL hasCenter = NGQQComputeScreenCenter(binding.source, &center);
    if (!hasCenter && binding.hasLastScreenCenter) {
        center = binding.lastScreenCenter;
        hasCenter = YES;
    }
    if ((!list || !path) && (!window || !hasCenter)) return;

    TSQQReplayTicket *existing = NGQQLookupTicket(list, window);
    if (existing && existing.lastBinding == binding && existing.hasTargetValue &&
        existing.value == value && existing.lastResetVersion == binding.resetVersion &&
        (existing.hasReplayed || [binding.visual isGlassAnimating] ||
         ([binding.visual didCompleteGlassTransition] && [binding.visual currentNativeValue] == value))) {
        return;
    }

    TSQQReplayTicket *ticket = [TSQQReplayTicket new];
    ticket.path = path;
    ticket.list = list;
    ticket.window = window;
    ticket.screenCenter = center;
    ticket.hasScreenCenter = hasCenter;
    ticket.fromValue = !value;
    ticket.hasTargetValue = YES;
    ticket.value = value;
    ticket.expires = CACurrentMediaTime() + 0.85;
    ticket.lastBinding = binding;
    ticket.lastResetVersion = binding.resetVersion;
    ticket.hasReplayed = NO;
    NGQQStoreTicket(ticket, list, window);
}

static BOOL NGQQTryReplayForBinding(TSQQBinding *binding, UIView *list, NSIndexPath *path) {
    if (!binding) return NO;
    UISwitch *source = binding.source;
    if (!source || !source.window || source.hidden || !source.enabled) return NO;
    TSQQReplayTicket *ticket = NGQQLookupTicket(list ?: binding.list, source.window ?: binding.window);
    if (!ticket) return NO;
    if (!NGQQTicketMatches(ticket, source, list ?: binding.list, path ?: binding.path)) return NO;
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
    binding.preTouchValue = ticket.value;
    [binding.visual replayNativeTransition:ticket.value];
    return YES;
}

static UISwitch *NGQQFindSwitchForTicket(TSQQReplayTicket *ticket) {
    if (!ticket) return nil;
    UIView *list = ticket.list;
    if (list && list.window && ticket.path) {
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
        if (cell && cell.window) {
            UISwitch *sw = NGQQFindSwitchInView(cell);
            if (sw && sw.window) return sw;
        }
    }
    UIWindow *window = ticket.window;
    if (!window || !ticket.hasScreenCenter) return nil;
    UISwitch *best = nil;
    CGFloat bestDist = 28.0;
    for (UISwitch *sw in NGQQSources().allObjects) {
        if (!sw.window || sw.window != window || sw.hidden) continue;
        if (NGQQIsScrolling(sw)) continue;
        CGPoint pt = CGPointZero;
        if (!NGQQComputeScreenCenter(sw, &pt)) continue;
        CGFloat d = hypot(pt.x - ticket.screenCenter.x, pt.y - ticket.screenCenter.y);
        if (d <= bestDist) {
            bestDist = d;
            best = sw;
        }
    }
    return best;
}

static void NGQQRunScheduledReplay(TSQQReplayTicket *ticket, NSInteger stepIndex) {
    if (!ticket) return;
    UIView *list = ticket.list;
    UIWindow *window = ticket.window;
    BOOL stillActive = (list && objc_getAssociatedObject(list, &kNGQQReplayKey) == ticket) ||
                       (window && objc_getAssociatedObject(window, &kNGQQWindowReplayKey) == ticket);
    if (!stillActive) {
        ticket.scheduled = NO;
        return;
    }
    if (CACurrentMediaTime() > ticket.expires || (!list.window && !window)) {
        ticket.scheduled = NO;
        return;
    }

    BOOL finished = NO;
    UISwitch *sw = NGQQFindSwitchForTicket(ticket);
    if (sw && sw.window) {
        TSQQBinding *binding = objc_getAssociatedObject(sw, &kTSQQBinding);
        if (!binding) {
            NGQQRefreshSwitch(sw);
            binding = objc_getAssociatedObject(sw, &kTSQQBinding);
        }
        if (binding) {
            UIView *cell = nil, *curList = nil; NSIndexPath *curPath = nil;
            NGQQIdentity(sw, &cell, &curList, &curPath);
            NGQQTryReplayForBinding(binding, curList ?: list, curPath ?: ticket.path);
            if (ticket.hasTargetValue && sw.isOn == ticket.value) {
                BOOL landed = ([binding.visual didCompleteGlassTransition] &&
                               [binding.visual currentNativeValue] == ticket.value);
                if (landed) {
                    finished = YES;
                }
            }
        }
    }

    // Cover both synchronous reloads (0-25ms) and asynchronous QQ reloads (60-180ms).
    static const NSTimeInterval kDelays[] = { 0.025, 0.035, 0.050, 0.070 };
    static const NSInteger kDelayCount = (NSInteger)(sizeof(kDelays) / sizeof(kDelays[0]));
    if (finished || stepIndex >= kDelayCount) {
        ticket.scheduled = NO;
        return;
    }
    NSTimeInterval delay = kDelays[stepIndex];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NGQQRunScheduledReplay(ticket, stepIndex + 1);
    });
}

static void NGQQScheduleReplayForHost(UIView *list, UIWindow *window) {
    if ((!list && !window) || !NSThread.isMainThread) return;
    TSQQReplayTicket *ticket = NGQQLookupTicket(list, window);
    if (!ticket) return;
    if (ticket.scheduled) return;
    ticket.scheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        NGQQRunScheduledReplay(ticket, 0);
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
    if (cell && self.cell && cell != self.cell) return NO;
    if (list && self.list && list != self.list) return NO;
    // Allow transient nil indexPath/list while QQ reloads the row mid-animation.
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
    self.window = self.source.window;
    CGPoint pt = CGPointZero;
    if (NGQQComputeScreenCenter(self.source, &pt)) {
        self.lastScreenCenter = pt;
        self.hasLastScreenCenter = YES;
    }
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
    // Always arm and schedule BEFORE native UISwitch fires QQ's synchronous
    // valueChanged/reloadData, even if touchesCancelled: fired due to UIKit
    // handing off the touch to UISwitch's internal recognizer.
    NGQQArmPendingReplay(self, self.preTouchValue);
    NGQQScheduleReplayForHost(self.list, self.source.window ?: self.window);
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
        self.preTouchValue = currentVal;
        NGQQArmReplay(self, currentVal);
    }
    if (![self ownerIsCurrent]) {
        self.resetVersion++;
        [self.visual cancelNativeVisual];
        if (!effectiveCancelled) {
            NGQQScheduleReplayForHost(self.list, self.source.window ?: self.window);
        }
        return;
    }
    [self.visual endNativeTouch:currentVal cancelled:effectiveCancelled];
    if (!effectiveCancelled && flipped) {
        NGQQScheduleReplayForHost(self.list, self.source.window ?: self.window);
    }
}
- (void)valueChanged:(UISwitch *)source {
    if (source != self.source || ![self ownerIsCurrent]) return;
    BOOL val = source.isOn;
    CFTimeInterval now = CACurrentMediaTime();
    if (self.touching || self.ending || (now - self.lastInteractionTime) < 0.75) {
        NGQQArmReplay(self, val);
        if (!self.touching && !self.ending) {
            BOOL alreadyDone = ([self.visual didCompleteGlassTransition] &&
                                [self.visual currentNativeValue] == val);
            if (![self.visual isGlassAnimating] && !alreadyDone) {
                self.preTouchValue = val;
                [self.visual replayNativeTransition:val];
            }
            NGQQScheduleReplayForHost(self.list, source.window ?: self.window);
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
    UIWindow *window = source.window ?: binding.window;
    if (binding.touching || binding.ending || [binding.visual isGlassAnimating]) {
        NGQQArmPendingReplay(binding, binding.preTouchValue);
    }
    binding.refreshing = YES; binding.generation++; binding.detachToken++;
    binding.touching = NO; binding.ending = NO;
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
    if (list || window) NGQQScheduleReplayForHost(list, window);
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
    CGPoint pt = CGPointZero;
    if (NGQQComputeScreenCenter(source, &pt)) {
        binding.window = source.window;
        binding.lastScreenCenter = pt;
        binding.hasLastScreenCenter = YES;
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
    if (!NGSwitchEnabled()) { NGQQRemoveSwitch(source); return; }
    TSQQBinding *binding = objc_getAssociatedObject(source, &kTSQQBinding);
    if (binding.refreshing) return;

    if (!source.superview || !source.window) {
        if (binding && (binding.touching || binding.ending || [binding.visual isGlassAnimating])) {
            UIView *oldList = binding.list;
            UIWindow *oldWindow = binding.window;
            NGQQArmPendingReplay(binding, binding.preTouchValue);
            NGQQScheduleReplayForHost(oldList, oldWindow);
            binding.detachToken++;
            NSUInteger token = binding.detachToken;
            __weak UISwitch *weakSource = source;
            __weak TSQQBinding *weakBinding = binding;
            dispatch_async(dispatch_get_main_queue(), ^{
                UISwitch *cur = weakSource;
                TSQQBinding *b = weakBinding;
                if (!cur || !b || b.detachToken != token) return;
                if (!cur.window || !cur.superview) {
                    NGQQRemoveSwitch(cur);
                }
            });
            return;
        }
        NGQQRemoveSwitch(source);
        return;
    }

    if (CGRectIsEmpty(source.bounds)) {
        if (binding && binding.visual) {
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            binding.visual.hidden = YES;
            [CATransaction commit];
        }
        return;
    }

    if (!binding) {
        if (!NGHasMetalLibrary()) return;
        static Class qqSwitchClass;
        if (!qqSwitchClass) qqSwitchClass = NSClassFromString(@"TSQQTheseusSwitch");
        Class cls = qqSwitchClass; if (!cls) return;
        binding = [TSQQBinding new]; binding.source = source;
        binding.attachedTime = CACurrentMediaTime();
        binding.preTouchValue = source.isOn;
        binding.clips = source.clipsToBounds; binding.layers = [NSMutableArray array];
        binding.visual = [[cls alloc] initWithFrame:CGRectMake(0,0,63,28)];
        if (!binding.visual) return;
        binding.visual.userInteractionEnabled = NO;
        binding.visual.accessibilityElementsHidden = YES;
        __weak TSQQBinding *weak = binding;
        binding.visual.ownerIsCurrent = ^BOOL { return [weak ownerIsCurrent]; };
        binding.visual.onVisualInterrupted = ^{
            TSQQBinding *b = weak;
            if (!b) return;
            b.resetVersion++;
            NGQQScheduleReplayForHost(b.list, b.source.window ?: b.window);
        };
        binding.observer = [[TSQQTouchObserver alloc] initWithTarget:nil action:NULL];
        binding.observer.binding = binding;
        binding.observer.cancelsTouchesInView = NO;
        binding.observer.delaysTouchesBegan = NO; binding.observer.delaysTouchesEnded = NO;
        objc_setAssociatedObject(source, &kTSQQBinding, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [NGQQSources() addObject:source];
        [source addGestureRecognizer:binding.observer];
        [source addTarget:binding action:@selector(valueChanged:) forControlEvents:UIControlEventValueChanged];
    }

    binding.detachToken++;
    binding.refreshing = YES;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    @try {
        UIView *cell = nil, *list = nil; NSIndexPath *path = nil;
        NGQQIdentity(source, &cell, &list, &path);
        UIWindow *window = source.window;
        binding.window = window;
        CGPoint center = CGPointZero;
        if (NGQQComputeScreenCenter(source, &center)) {
            binding.lastScreenCenter = center;
            binding.hasLastScreenCenter = YES;
        }
        BOOL cellChanged = (cell != nil && binding.cell != nil && binding.cell != cell);
        BOOL listChanged = (list != nil && binding.list != nil && binding.list != list);
        BOOL pathChanged = (path != nil && binding.path != nil && ![path isEqual:binding.path]);
        BOOL identityChanged = cellChanged || listChanged || pathChanged;
        if (identityChanged) {
            UIView *oldList = binding.list;
            UIWindow *oldWindow = window;
            if (binding.touching || binding.ending || [binding.visual isGlassAnimating]) {
                NGQQArmPendingReplay(binding, binding.preTouchValue);
                NGQQScheduleReplayForHost(oldList, oldWindow);
            }
            binding.generation++; binding.resetVersion++; binding.touching = NO; binding.ending = NO;
            [binding.visual cancelNativeVisual];
            binding.parent = source.superview; binding.cell = cell; binding.list = list; binding.path = path;
        } else {
            if (binding.parent != source.superview) binding.parent = source.superview;
            if (cell && !binding.cell) binding.cell = cell;
            if (list && !binding.list) binding.list = list;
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
                } else if ((CACurrentMediaTime() - binding.lastInteractionTime) < 0.75 &&
                    source.isOn != [binding.visual currentNativeValue] &&
                    ![binding.visual isGlassAnimating] &&
                    !alreadyCompleted &&
                    !NGQQIsScrolling(source)) {
                    binding.preTouchValue = source.isOn;
                    NGQQArmReplay(binding, source.isOn);
                    [binding.visual replayNativeTransition:source.isOn];
                    replayed = YES;
                } else {
                    [binding.visual setNativeValue:source.isOn];
                }
            }
            if ((list || window) && !path) {
                NGQQScheduleReplayForHost(list ?: binding.list, window);
            }
        }
    } @finally { [CATransaction commit]; binding.refreshing = NO; }
}

void NGQQSyncSwitch(UISwitch *source) {
    NGQQSyncSwitchAnimated(source, NO);
}

void NGQQSyncSwitchAnimated(UISwitch *source, BOOL animated) {
    if (!NGIsQQSwitchHost() || !NSThread.isMainThread) return;
    TSQQBinding *binding = objc_getAssociatedObject(source, &kTSQQBinding);
    if (binding.refreshing) return;
    if (animated && binding && source.window && TSQQVisualAlive(source) &&
        !binding.touching && !binding.ending && ![binding.visual isGlassAnimating] &&
        !NGQQIsScrolling(source) &&
        (CACurrentMediaTime() - binding.attachedTime) > 0.15 &&
        [binding.visual currentNativeValue] != source.isOn) {
        binding.preTouchValue = source.isOn;
        NGQQArmReplay(binding, source.isOn);
        [binding.visual replayNativeTransition:source.isOn];
        NGQQScheduleReplayForHost(binding.list, source.window);
        return;
    }
    NGQQRefreshSwitch(source);
}
