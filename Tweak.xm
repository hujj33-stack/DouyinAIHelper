#import <UIKit/UIKit.h>
#import "DAIConfig.h"
#import "DAIVideoExtractor.h"
#import "DAIFloatingButton.h"
#import "DAINoticeView.h"
#import "DAISettingsInjector.h"
#import "DAISettingsController.h"
#import "DAIJokerProfile.h"
#import "DAIPlaybackEnhance.h"
#import "DAIRecallGuard.h"
#import "DAILongPressInjector.h"
#import "DAILiveLocalGift.h"
#import "DAIConfirmGuard.h"
#import "DAIAutoSpark.h"
#import "DAIVoiceForwarder.h"
#import "DAIVideoMetaLabel.h"

%ctor {
    @autoreleasepool {
        // Defer minimal hooks onto main runloop so dyld cold launch has 0ms overhead!
        dispatch_async(dispatch_get_main_queue(), ^{
            [DAISettingsInjector install];
            [DAIJokerProfile install];
            [DAIPlaybackEnhance install];
            [DAIRecallGuard installIfEnabled];
            [DAILongPressInjector install];
            [DAILiveLocalGift installIfEnabled];
            [DAIConfirmGuard installIfNeeded];
            [DAIVoiceForwarder installIfNeeded];
            [DAIVideoMetaLabel install];
        });

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIWindow *win = [DAIVideoExtractor activeKeyWindow];
                if (!win) return;
                [DAIFloatingButton syncVisibilityWithConfig];
                [DAINoticeView showFirstLaunchNoticeIfNeededInWindow:win];
                [DAIAutoSpark checkOnAppActive];
            });
        }];
    }
}
