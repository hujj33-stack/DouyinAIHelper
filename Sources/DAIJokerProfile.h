#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface DAIJokerProfile : NSObject

+ (void)install;
+ (void)syncWithConfig;
+ (BOOL)isCurrentlyActive;
+ (nullable NSString *)activeTargetSummary;
+ (void)restoreOriginalProfileWithToast:(BOOL)showToast;

/// Triggered from Settings: input a Douyin ID or profile share link.
+ (void)promptTargetInputFromViewController:(UIViewController *)presenter onActivated:(nullable void (^)(void))onActivated;

/// Triggered from current video or visited profile.
+ (void)triggerFromCurrentScreenAuthor;

/// Mandatory compliance disclaimer gate (10s read + exact typed confirmation) required before enabling Joker Mode.
/// Other plugin features remain 100% usable even if the user declines this gate.
+ (void)presentDisclaimerGateFromViewController:(UIViewController *)presenter onAccepted:(nullable void (^)(void))onAccepted;

@end

NS_ASSUME_NONNULL_END
