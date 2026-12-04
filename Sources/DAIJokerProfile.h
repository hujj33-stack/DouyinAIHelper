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

@end

NS_ASSUME_NONNULL_END
