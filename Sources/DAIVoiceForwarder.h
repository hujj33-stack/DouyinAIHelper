#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Voice Message Forwarding & Custom Voice Duration (Douyin 40.6.0)
/// 1. Injects "转发语音" into native voice-bubble long-press menu
/// 2. Extracts cached local raw audio file + exact duration into safe staging cache
/// 3. Re-uploads via native Douyin IM voice pipeline (works across DMs & group chats) + supports recipient-visible custom duration
@interface DAIVoiceForwarder : NSObject

+ (void)installIfNeeded;
+ (BOOL)hasAnyVoiceFeatureEnabled;
+ (NSString *)summaryTextForCurrentConfig;
+ (NSString *)diagnosticReport;
+ (UIViewController *)createSettingsViewController;

@end

NS_ASSUME_NONNULL_END
