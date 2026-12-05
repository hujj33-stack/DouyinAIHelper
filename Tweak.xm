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

@interface DAIGestureBridge : NSObject
+ (instancetype)shared;
- (void)installFallbackGestureIfNeededInWindow:(UIWindow *)window;
@end

@implementation DAIGestureBridge

+ (instancetype)shared {
    static DAIGestureBridge *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[DAIGestureBridge alloc] init];
    });
    return inst;
}

- (void)installFallbackGestureIfNeededInWindow:(UIWindow *)window {
    if (!window) return;
    for (UIGestureRecognizer *gr in window.gestureRecognizers) {
        if ([gr.name isEqualToString:@"DAITripleFingerSettingsGesture"]) {
            return;
        }
    }
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTripleFingerDoubleTap)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.name = @"DAITripleFingerSettingsGesture";
    [window addGestureRecognizer:tap];
}

- (void)handleTripleFingerDoubleTap {
    [DAISettingsController presentFromTopViewController];
}

@end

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
        });

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIWindow *win = [DAIVideoExtractor activeKeyWindow];
                if (!win) return;
                [[DAIGestureBridge shared] installFallbackGestureIfNeededInWindow:win];
                [DAIFloatingButton syncVisibilityWithConfig];
                [DAINoticeView showFirstLaunchNoticeIfNeededInWindow:win];
            });
        }];
    }
}
