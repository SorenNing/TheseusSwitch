#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString * _Nullable NGInstallPrefixPath(void);
FOUNDATION_EXPORT NSBundle * _Nullable NGBundleResources(void);
FOUNDATION_EXPORT const uint8_t * _Nullable NGEmbeddedMetallibBytes(size_t *outLength);
FOUNDATION_EXPORT dispatch_data_t _Nullable NGCreateEmbeddedMetallibDispatchData(void);
FOUNDATION_EXPORT BOOL NGHasMetalLibrary(void);
FOUNDATION_EXPORT NSArray<NSString *> *NGPreferencePaths(void);
FOUNDATION_EXPORT NSDictionary *NGReadPreferences(void);
FOUNDATION_EXPORT BOOL NGStorePreference(NSString *key, id value);
FOUNDATION_EXPORT void NGPreferencesReload(void);
FOUNDATION_EXPORT BOOL NGSwitchEnabled(void);
FOUNDATION_EXPORT void NGRemoveAllSwitches(void);
FOUNDATION_EXPORT void NGRefreshSwitch(UISwitch *source);
FOUNDATION_EXPORT void NGRefreshAllSwitches(void);
FOUNDATION_EXPORT void NGSyncSwitchGeometry(UISwitch *source);
FOUNDATION_EXPORT void NGRemoveSwitch(UISwitch *source);
FOUNDATION_EXPORT void NGScheduleSwitchSync(UISwitch *source);
FOUNDATION_EXPORT void NGScheduleSwitchSyncAnimated(UISwitch *source, BOOL animated);
FOUNDATION_EXPORT void NGClockResetAlarmCell(UIView *view);
FOUNDATION_EXPORT void NGClockResetAlarmCellForRow(UIView *view, UITableView * _Nullable table, NSIndexPath * _Nullable path);
FOUNDATION_EXPORT void NGClockScheduleReplay(UITableView * _Nullable table);
FOUNDATION_EXPORT BOOL NGClockHasSwitchOverlay(UISwitch *source);
FOUNDATION_EXPORT BOOL NGHandleSwitchAlpha(UISwitch *source, CGFloat alpha);
FOUNDATION_EXPORT void NGRefreshAll(void);

FOUNDATION_EXPORT BOOL NGIsQQSwitchHost(void);
FOUNDATION_EXPORT void NGQQRefreshSwitch(UISwitch *source);
FOUNDATION_EXPORT void NGQQSyncSwitchGeometry(UISwitch *source);
FOUNDATION_EXPORT void NGQQSyncSwitch(UISwitch *source);
FOUNDATION_EXPORT void NGQQSyncSwitchAnimated(UISwitch *source, BOOL animated);
FOUNDATION_EXPORT void NGQQRemoveSwitch(UISwitch *source);
FOUNDATION_EXPORT void NGQQRemoveAllSwitches(void);

@protocol NGSwitchComponent <NSObject>
@property(nonatomic,copy,nullable) void (^onChanged)(BOOL value);
@property(nonatomic,getter=isOn) BOOL on;
- (BOOL)clockTouchActive;
- (BOOL)isGlassAnimating;
- (BOOL)didCompleteGlassTransition;
- (void)resetForClockReuse:(BOOL)value;
- (void)replayClockTransition:(BOOL)value;
- (void)replayReloadTransition:(BOOL)value;
- (void)setOn:(BOOL)value animated:(BOOL)animated;
@end
NS_ASSUME_NONNULL_END
