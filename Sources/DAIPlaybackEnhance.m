#import "DAIPlaybackEnhance.h"
#import "DAIConfig.h"
#import "DAISafeHook.h"
#import "DAIVideoExtractor.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

#pragma mark - Runtime State & Diagnostic Log

static BOOL gDAIPlaybackInstalled = NO;
static NSMutableArray<NSString *> *gDAIPlaybackHookLogs = nil;
static NSHashTable *gDAITabBarViews = nil;
static NSHashTable *gDAISpeedControllers = nil;
static CFTimeInterval gDAILastAutoNextTS = 0;

static void DAIPLogHook(NSString *category, NSString *clsName, NSString *selName, BOOL ok, NSString *detail) {
    if (!gDAIPlaybackHookLogs) gDAIPlaybackHookLogs = [NSMutableArray array];
    NSString *mark = ok ? @"✅" : @"⚪";
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@.%@ %@", mark, category, clsName, selName, detail ?: @""];
    [gDAIPlaybackHookLogs addObject:line];
}

#pragma mark - Safe KVC & Type Helpers

static id DAIPKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (NSException *e) {
        return nil;
    }
}

static BOOL DAIPBoolProp(id obj, NSString *key) {
    id v = DAIPKVC(obj, key);
    if ([v respondsToSelector:@selector(boolValue)]) {
        return [v boolValue];
    }
    return NO;
}

static long long DAIPLongLongProp(id obj, NSString *key) {
    id v = DAIPKVC(obj, key);
    if ([v respondsToSelector:@selector(longLongValue)]) {
        return [v longLongValue];
    }
    return 0;
}

static NSString *DAIPMethodTypeDesc(Class cls, SEL sel) {
    if (!cls || !sel) return @"(类不存在)";
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return @"(方法不存在)";
    const char *enc = method_getTypeEncoding(m);
    return enc ? [NSString stringWithUTF8String:enc] : @"(未知签名)";
}

static char DAIPArgTypeChar(id target, SEL sel, unsigned int argIndex) {
    if (!target || !sel) return '\0';
    Method m = class_getInstanceMethod([target class], sel);
    if (!m || argIndex >= method_getNumberOfArguments(m)) return '\0';
    char *t = method_copyArgumentType(m, argIndex);
    if (!t) return '\0';
    char c = t[0];
    // Skip qualifiers
    const char *p = t;
    while (*p == 'r' || *p == 'n' || *p == 'N' || *p == 'o' || *p == 'O' || *p == 'R' || *p == 'V') p++;
    c = *p;
    free(t);
    return c;
}

static char DAIPReturnTypeChar(Class cls, SEL sel) {
    if (!cls || !sel) return '\0';
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return '\0';
    char *t = method_copyReturnType(m);
    if (!t) return '\0';
    const char *p = t;
    while (*p == 'r' || *p == 'n' || *p == 'N' || *p == 'o' || *p == 'O' || *p == 'R' || *p == 'V') p++;
    char c = *p;
    free(t);
    return c;
}

/// Finds the exact AWE/AFD class that directly owns `sel` (never climbs into UIKit/Foundation classes).
static Class DAIPOwnerClassForSelector(Class startCls, SEL sel) {
    Class c = startCls;
    while (c) {
        NSString *name = NSStringFromClass(c);
        if (![name hasPrefix:@"AWE"] && ![name hasPrefix:@"AFD"] && ![name hasPrefix:@"_TtC"]) {
            break;
        }
        unsigned int count = 0;
        Method *list = class_copyMethodList(c, &count);
        BOOL found = NO;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(list[i]) == sel) {
                found = YES;
                break;
            }
        }
        if (list) free(list);
        if (found) return c;
        c = class_getSuperclass(c);
    }
    return startCls;
}

static BOOL DAIPSwizzleOwned(Class startCls, SEL sel, char expectedRet, const char *expectedArgs, IMP repl, Class *outOwner) {
    if (!startCls || !sel) return NO;
    Class owner = DAIPOwnerClassForSelector(startCls, sel);
    if (outOwner) *outOwner = owner;
    return (DAISafeSwizzle(owner, sel, NO, expectedRet, expectedArgs, repl) != NULL);
}

static BOOL DAIPAwemeIsAlbum(id aweme) {
    if (!aweme) return NO;
    id imgs = DAIPKVC(aweme, @"images");
    if ([imgs isKindOfClass:[NSArray class]] && [(NSArray *)imgs count] > 0) return YES;
    id album = DAIPKVC(aweme, @"albumImages");
    if ([album isKindOfClass:[NSArray class]] && [(NSArray *)album count] > 0) return YES;
    long long awemeType = DAIPLongLongProp(aweme, @"awemeType");
    if (awemeType == 68) return YES; // Douyin multi-photo album type
    return NO;
}

static BOOL DAIPAwemeIsLive(id aweme) {
    if (!aweme) return NO;
    if (DAIPKVC(aweme, @"liveRoomModel") != nil) return YES;
    if (DAIPKVC(aweme, @"liveStreamURL") != nil) return YES;
    if (DAIPBoolProp(aweme, @"isLive")) return YES;
    long long awemeType = DAIPLongLongProp(aweme, @"awemeType");
    if (awemeType == 101) return YES; // Douyin live feed card
    return NO;
}

static BOOL DAIPAwemeIsAd(id aweme) {
    if (!aweme) return NO;
    if (DAIPBoolProp(aweme, @"isAds")) return YES;
    if (DAIPBoolProp(aweme, @"isAd")) return YES;
    if (DAIPBoolProp(aweme, @"isAdLifePromote")) return YES;
    if (DAIPBoolProp(aweme, @"isDouPlusVideo")) return YES;
    if (DAIPKVC(aweme, @"adInfo") != nil) return YES;
    if (DAIPLongLongProp(aweme, @"adAwemeSource") > 0) return YES;
    return NO;
}

static long long DAIPAwemeDiggCount(id aweme) {
    if (!aweme) return -1;
    id stats = DAIPKVC(aweme, @"statistics");
    if (stats) {
        id dc = DAIPKVC(stats, @"diggCount") ?: DAIPKVC(stats, @"digg_count");
        if ([dc respondsToSelector:@selector(longLongValue)]) {
            return [dc longLongValue];
        }
    }
    id direct = DAIPKVC(aweme, @"diggCount");
    if ([direct respondsToSelector:@selector(longLongValue)]) {
        return [direct longLongValue];
    }
    return -1;
}

#pragma mark - 1. Auto-Play Next Video (原生 AutoPlay 引擎 + 循环播完兜底)

static BOOL DAI_Hook_AutoPlayReturnYES_0(id self, SEL _cmd) {
    if ([DAIConfig shared].playbackAutoPlayNext) {
        return YES;
    }
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) return ((BOOL (*)(id, SEL))orig)(self, _cmd);
    return NO;
}

static NSInteger DAI_Hook_AutoPlayStateInt_0(id self, SEL _cmd) {
    if ([DAIConfig shared].playbackAutoPlayNext) {
        return 1;
    }
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) return ((NSInteger (*)(id, SEL))orig)(self, _cmd);
    return 0;
}

static BOOL DAI_Hook_AutoPlayReturnYES_1Obj(id self, SEL _cmd, id arg1) {
    if ([DAIConfig shared].playbackAutoPlayNext) {
        return YES;
    }
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) return ((BOOL (*)(id, SEL, id))orig)(self, _cmd, arg1);
    return NO;
}

static BOOL DAIPFeedContainerHasBlockingOverlay(id feedVC) {
    if (!feedVC) return YES;
    if ([feedVC isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)feedVC;
        if (vc.presentedViewController != nil) return YES;
        if (!vc.isViewLoaded || vc.view.window == nil) return YES;
    }
    if ([[UIApplication sharedApplication] applicationState] != UIApplicationStateActive) return YES;
    for (NSString *flag in @[@"isCommentPanelShowing", @"isLikeUserPanelShowing", @"isRelatedVideoPanelShowing",
                             @"isVideoRelatedPanelShowing", @"isAITextPanelShowing", @"isLongPressPanelShowing"]) {
        if (DAIPBoolProp(feedVC, flag)) return YES;
    }
    id interact = DAIPKVC(feedVC, @"currentInteractionController");
    if (interact) {
        if (DAIPBoolProp(interact, @"isInteracting") ||
            DAIPBoolProp(interact, @"isCommerceInteracting") ||
            DAIPBoolProp(interact, @"isLongPressPanelShowing") ||
            DAIPBoolProp(interact, @"sharePanelShowed")) {
            return YES;
        }
    }
    id tv = DAIPKVC(feedVC, @"tableView");
    if ([tv isKindOfClass:[UIScrollView class]]) {
        UIScrollView *sv = (UIScrollView *)tv;
        if (sv.isDragging || sv.isTracking || sv.isDecelerating) return YES;
    }
    return NO;
}

static UIViewController *DAIPFindFeedTableVCFromObject(id obj) {
    if (!obj) return nil;
    Class feedCls = NSClassFromString(@"AWEFeedTableViewController");
    Class detailCls = NSClassFromString(@"AWEAwemeDetailTableViewController");

    if ((feedCls && [obj isKindOfClass:feedCls]) || (detailCls && [obj isKindOfClass:detailCls])) {
        return (UIViewController *)obj;
    }
    UIResponder *cur = [obj isKindOfClass:[UIResponder class]] ? (UIResponder *)obj : nil;
    if (!cur) {
        id vc = DAIPKVC(obj, @"viewController") ?: DAIPKVC(obj, @"parentViewController") ?: DAIPKVC(obj, @"container");
        if ([vc isKindOfClass:[UIResponder class]]) cur = (UIResponder *)vc;
    }
    NSInteger hops = 0;
    while (cur && hops < 24) {
        if ((feedCls && [cur isKindOfClass:feedCls]) || (detailCls && [cur isKindOfClass:detailCls])) {
            return (UIViewController *)cur;
        }
        if ([cur isKindOfClass:[UIViewController class]]) {
            UIViewController *p = ((UIViewController *)cur).parentViewController;
            cur = p ?: cur.nextResponder;
        } else {
            cur = cur.nextResponder;
        }
        hops++;
    }
    return nil;
}

static void DAIPTriggerScrollToNextOnFeedVC(UIViewController *feedVC) {
    if (!feedVC || ![DAIConfig shared].playbackAutoPlayNext) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - gDAILastAutoNextTS < 1.2) return;
    if (DAIPFeedContainerHasBlockingOverlay(feedVC)) return;

    gDAILastAutoNextTS = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![DAIConfig shared].playbackAutoPlayNext) return;
        if (DAIPFeedContainerHasBlockingOverlay(feedVC)) return;

        SEL s0 = NSSelectorFromString(@"scrollToNextVideo");
        if ([feedVC respondsToSelector:s0]) {
            @try { ((void (*)(id, SEL))objc_msgSend)(feedVC, s0); return; } @catch (NSException *e) {}
        }
        SEL s1 = NSSelectorFromString(@"scrollToNextVideo:");
        if ([feedVC respondsToSelector:s1]) {
            char aType = DAIPArgTypeChar(feedVC, s1, 2);
            @try {
                if (aType == 'B' || aType == 'c' || aType == 'C') {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(feedVC, s1, YES);
                } else {
                    ((void (*)(id, SEL, id))objc_msgSend)(feedVC, s1, nil);
                }
                return;
            } @catch (NSException *e) {}
        }
        id tvObj = DAIPKVC(feedVC, @"tableView");
        if ([tvObj isKindOfClass:[UITableView class]]) {
            UITableView *tv = (UITableView *)tvObj;
            NSInteger curIdx = (NSInteger)DAIPLongLongProp(feedVC, @"currentIndex");
            NSInteger total = [tv numberOfRowsInSection:0];
            if (curIdx >= 0 && curIdx + 1 < total) {
                [tv scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:curIdx + 1 inSection:0]
                          atScrollPosition:UITableViewScrollPositionTop
                                  animated:YES];
            }
        }
    });
}

static void DAI_Hook_PlayerWillLoop_1Obj(id self, SEL _cmd, id player) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) {
        ((void (*)(id, SEL, id))orig)(self, _cmd, player);
    }
    if ([DAIConfig shared].playbackAutoPlayNext) {
        UIViewController *feedVC = DAIPFindFeedTableVCFromObject(self);
        if (feedVC) {
            DAIPTriggerScrollToNextOnFeedVC(feedVC);
        }
    }
}

#pragma mark - 2. Default Playback Speed (AWEDPlayerSpeedController 精准适配)

static void DAIPApplyRateToTarget(id target, double rate) {
    if (!target) return;
    SEL setRateSel = NSSelectorFromString(@"setPlaybackRate:");
    if (![target respondsToSelector:setRateSel]) return;
    char argType = DAIPArgTypeChar(target, setRateSel, 2);
    @try {
        if (argType == 'f') {
            ((void (*)(id, SEL, float))objc_msgSend)(target, setRateSel, (float)rate);
        } else if (argType == 'd') {
            ((void (*)(id, SEL, double))objc_msgSend)(target, setRateSel, rate);
        }
    } @catch (NSException *e) {}
}

static void DAIPApplyDefaultSpeedToSpeedController(id speedCtrl) {
    if (!speedCtrl) return;
    double targetRate = [DAIConfig shared].playbackDefaultRate;
    if (fabs(targetRate - 1.0) < 0.05) return;

    // Respect user long-press fast speed
    if (DAIPBoolProp(speedCtrl, @"isInLongPressSpeed")) return;
    id speedContainer = DAIPKVC(speedCtrl, @"speedContainer");
    if (speedContainer && DAIPBoolProp(speedContainer, @"isInLongPressFastSpeed")) return;

    // Skip photo albums & live rooms
    id aweme = DAIPKVC(speedCtrl, @"awemeModel") ?: DAIPKVC(speedCtrl, @"model");
    if (DAIPAwemeIsAlbum(aweme) || DAIPAwemeIsLive(aweme)) return;

    // Apply on AWEDPlayerSpeedController itself AND its playerController if present
    DAIPApplyRateToTarget(speedCtrl, targetRate);
    id pc = DAIPKVC(speedCtrl, @"playerController") ?: DAIPKVC(speedCtrl, @"playerViewController");
    if (pc && pc != speedCtrl) {
        DAIPApplyRateToTarget(pc, targetRate);
    }
}

static void DAI_Hook_Speed_SetData(id self, SEL _cmd, id data) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, data);
    if (!gDAISpeedControllers) gDAISpeedControllers = [NSHashTable weakObjectsHashTable];
    [gDAISpeedControllers addObject:self];
    if (fabs([DAIConfig shared].playbackDefaultRate - 1.0) > 0.05) {
        __weak id weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakSelf) DAIPApplyDefaultSpeedToSpeedController(weakSelf);
        });
    }
}

static void DAI_Hook_Speed_OnPlayerPlay(id self, SEL _cmd, id player, BOOL ifPlay) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, id, BOOL))orig)(self, _cmd, player, ifPlay);
    if (!gDAISpeedControllers) gDAISpeedControllers = [NSHashTable weakObjectsHashTable];
    [gDAISpeedControllers addObject:self];
    if (ifPlay && fabs([DAIConfig shared].playbackDefaultRate - 1.0) > 0.05) {
        DAIPApplyDefaultSpeedToSpeedController(self);
        if (player) DAIPApplyRateToTarget(player, [DAIConfig shared].playbackDefaultRate);
    }
}

static void DAI_Hook_Speed_ViewWillAppear(id self, SEL _cmd) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    if (!gDAISpeedControllers) gDAISpeedControllers = [NSHashTable weakObjectsHashTable];
    [gDAISpeedControllers addObject:self];
    if (fabs([DAIConfig shared].playbackDefaultRate - 1.0) > 0.05) {
        DAIPApplyDefaultSpeedToSpeedController(self);
    }
}

#pragma mark - 3. Smart Recommend Feed Filters (AWEHotListDataController 精准过滤)

static BOOL DAIPHotListShouldFilter(id controller) {
    Class hotCls = NSClassFromString(@"AWEHotListDataController");
    if (hotCls && ![controller isKindOfClass:hotCls]) {
        return NO;
    }
    DAIConfig *cfg = [DAIConfig shared];
    if (!cfg.playbackFilterAds && !cfg.playbackFilterLive && cfg.playbackLowLikesMin <= 0) {
        return NO;
    }
    id refer = DAIPKVC(controller, @"referString");
    if ([refer isKindOfClass:[NSString class]] && [(NSString *)refer length] > 0) {
        if (![(NSString *)refer containsString:@"homepage_hot"]) {
            return NO;
        }
    }
    return YES;
}

static NSArray *DAIPFilterAwemeArray(NSArray *input) {
    if (![input isKindOfClass:[NSArray class]] || input.count <= 1) return input;
    DAIConfig *cfg = [DAIConfig shared];
    BOOL filterAds = cfg.playbackFilterAds;
    BOOL filterLive = cfg.playbackFilterLive;
    NSInteger minLikes = cfg.playbackLowLikesMin;

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:input.count];
    for (id item in input) {
        if (filterAds && DAIPAwemeIsAd(item)) continue;
        if (filterLive && DAIPAwemeIsLive(item)) continue;
        if (minLikes > 0) {
            long long digg = DAIPAwemeDiggCount(item);
            if (digg >= 0 && digg < (long long)minLikes) continue;
        }
        [kept addObject:item];
    }
    // Anti-empty-batch guard: never let Douyin's feed receive an empty array if input was non-empty
    if (kept.count == 0) {
        return @[input.firstObject];
    }
    return [kept copy];
}

// _refreshDataSourceWithArray:cleanRefresh:requestId: (void return)
static void DAI_Hook_HotRefresh_Void(id self, SEL _cmd, id arr, BOOL cleanRefresh, id reqId) {
    id useArr = DAIPHotListShouldFilter(self) ? DAIPFilterAwemeArray(arr) : arr;
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, id, BOOL, id))orig)(self, _cmd, useArr, cleanRefresh, reqId);
}

// _refreshDataSourceWithArray:cleanRefresh:requestId: (id return)
static id DAI_Hook_HotRefresh_Obj(id self, SEL _cmd, id arr, BOOL cleanRefresh, id reqId) {
    id useArr = DAIPHotListShouldFilter(self) ? DAIPFilterAwemeArray(arr) : arr;
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) return ((id (*)(id, SEL, id, BOOL, id))orig)(self, _cmd, useArr, cleanRefresh, reqId);
    return useArr;
}

// _loadmoreDataSourceWithArray:requestId: (void return)
static void DAI_Hook_HotLoadMore_Void(id self, SEL _cmd, id arr, id reqId) {
    id useArr = DAIPHotListShouldFilter(self) ? DAIPFilterAwemeArray(arr) : arr;
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, useArr, reqId);
}

// _loadmoreDataSourceWithArray:requestId: (id return)
static id DAI_Hook_HotLoadMore_Obj(id self, SEL _cmd, id arr, id reqId) {
    id useArr = DAIPHotListShouldFilter(self) ? DAIPFilterAwemeArray(arr) : arr;
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) return ((id (*)(id, SEL, id, id))orig)(self, _cmd, useArr, reqId);
    return useArr;
}

#pragma mark - 4. Immersive Fullscreen (3层精准适配：视频/Feed全屏延伸 + 透明底栏 + 进度条底色清除)

static BOOL DAIPViewIsInHomeFeed(UIView *v) {
    if (![v isKindOfClass:[UIView class]]) return NO;
    UIView *cur = v;
    NSInteger hops = 0;
    while (cur && hops < 18) {
        NSString *name = NSStringFromClass([cur class]);
        if ([name containsString:@"AWEFeedTableView"] ||
            [name containsString:@"AWEFeedCell"] ||
            [name containsString:@"AWEFeedView"]) {
            return YES;
        }
        cur = cur.superview;
        hops++;
    }
    // Fallback: check responder chain for AWEFeedTableViewController
    UIResponder *r = v.nextResponder;
    hops = 0;
    while (r && hops < 20) {
        NSString *rn = NSStringFromClass([r class]);
        if ([rn isEqualToString:@"AWEFeedTableViewController"]) return YES;
        if ([rn containsString:@"Profile"] || [rn containsString:@"Comment"] || [rn containsString:@"Detail"]) return NO;
        r = r.nextResponder;
        hops++;
    }
    return NO;
}

static BOOL DAIPRectLooksLikeTabBarClippedFullscreen(CGRect f, UIWindow *win) {
    if (!win) return NO;
    CGFloat winW = win.bounds.size.width;
    CGFloat winH = win.bounds.size.height;
    if (winW < 200.0 || winH < 400.0) return NO;
    // Douyin home feed clips video/table height to (winH - tabBarHeight), where tabBarHeight is ~49-95pt
    return (f.size.width >= winW - 8.0 &&
            f.size.height >= winH - 140.0 &&
            f.size.height < winH - 18.0 &&
            fabs(f.origin.y) <= 12.0);
}

static CGRect DAIPFullscreenAdjustedFrame(UIView *view, CGRect origFrame) {
    if (![DAIConfig shared].playbackHomeFullscreen || !view) return origFrame;
    NSString *clsName = NSStringFromClass([view class]);
    // Never alter UITableView / AWEFeedTableView frame directly (preserves pagingEnabled alignment)
    if ([view isKindOfClass:[UITableView class]] || [clsName containsString:@"TableView"]) return origFrame;
    UIWindow *win = view.window ?: [DAIVideoExtractor activeKeyWindow];
    if (!win) return origFrame;
    if (!DAIPRectLooksLikeTabBarClippedFullscreen(origFrame, win)) return origFrame;
    if (!DAIPViewIsInHomeFeed(view)) return origFrame;
    return CGRectMake(origFrame.origin.x, 0.0, origFrame.size.width, win.bounds.size.height);
}

static void DAIPExtendViewAndAncestorsForFullscreen(UIView *view) {
    if (![view isKindOfClass:[UIView class]] || ![DAIConfig shared].playbackHomeFullscreen) return;
    // ONLY relax clipsToBounds on ancestors (NEVER mutate .frame inside layoutSubviews -> prevents recursion!)
    UIView *cur = view.superview;
    NSInteger hops = 0;
    while (cur && hops < 8) {
        NSString *cn = NSStringFromClass([cur class]);
        if ([cur isKindOfClass:[UITableView class]] || [cn containsString:@"TableView"]) {
            break;
        }
        if (cur.clipsToBounds && DAIPViewIsInHomeFeed(cur)) {
            cur.clipsToBounds = NO;
        }
        cur = cur.superview;
        hops++;
    }
}

static void DAIPClearProgressBackingInView(UIView *root) {
    if (![root isKindOfClass:[UIView class]]) return;
    BOOL enabled = [DAIConfig shared].playbackHomeFullscreen;
    id under = DAIPKVC(root, @"progressSliderUnderView");
    if ([under isKindOfClass:[UIView class]]) {
        UIView *uv = (UIView *)under;
        if (enabled) {
            uv.backgroundColor = [UIColor clearColor];
            uv.hidden = YES;
        } else {
            uv.hidden = NO;
        }
    }
    if (enabled) {
        root.backgroundColor = [UIColor clearColor];
    }
}

static BOOL gDAITabBarUpdating = NO;

static void DAIPApplyFullscreenStyleToTabBar(UIView *tabBar) {
    if (![tabBar isKindOfClass:[UIView class]] || gDAITabBarUpdating) return;
    gDAITabBarUpdating = YES;
    BOOL enabled = [DAIConfig shared].playbackHomeFullscreen;

    NSArray<NSString *> *bgPropKeys = @[
        @"backgroundView", @"skinContainerView", @"separatorLine",
        @"awe_blurView", @"darkBackgroundImageView", @"lightBackgroundImageView",
        @"compactModeBackgroundView"
    ];

    if (enabled) {
        if (![tabBar.backgroundColor isEqual:[UIColor clearColor]]) {
            tabBar.backgroundColor = [UIColor clearColor];
        }
        // NOTE: NEVER mutate UITabBar standardAppearance/scrollEdgeAppearance/backgroundImage inside layoutSubviews!
        // Doing so triggers UIKit setNeedsLayout + didAddSubview recursion and freezes/crashes launch.
        for (NSString *k in bgPropKeys) {
            id sub = DAIPKVC(tabBar, k);
            if ([sub isKindOfClass:[UIView class]]) {
                UIView *sv = (UIView *)sub;
                if (!sv.hidden) sv.hidden = YES;
                if (sv.alpha != 0.0) sv.alpha = 0.0;
            }
        }
        for (UIView *sub in tabBar.subviews) {
            NSString *clsName = NSStringFromClass([sub class]);
            if ([clsName containsString:@"BarBackground"] ||
                [clsName containsString:@"TabBarBlurView"] ||
                [clsName containsString:@"SkinContainer"] ||
                [clsName containsString:@"BackgroundView"] ||
                [sub isKindOfClass:[UIVisualEffectView class]]) {
                if (!sub.hidden) sub.hidden = YES;
                if (sub.alpha != 0.0) sub.alpha = 0.0;
            }
        }
    } else {
        for (NSString *k in bgPropKeys) {
            id sub = DAIPKVC(tabBar, k);
            if ([sub isKindOfClass:[UIView class]]) {
                UIView *sv = (UIView *)sub;
                if (sv.hidden) sv.hidden = NO;
                if (sv.alpha != 1.0) sv.alpha = 1.0;
            }
        }
        for (UIView *sub in tabBar.subviews) {
            NSString *clsName = NSStringFromClass([sub class]);
            if ([clsName containsString:@"BarBackground"] ||
                [clsName containsString:@"TabBarBlurView"] ||
                [clsName containsString:@"SkinContainer"] ||
                [clsName containsString:@"BackgroundView"] ||
                [sub isKindOfClass:[UIVisualEffectView class]]) {
                if (sub.hidden) sub.hidden = NO;
                if (sub.alpha != 1.0) sub.alpha = 1.0;
            }
        }
    }
    gDAITabBarUpdating = NO;
}

static void DAI_Hook_TabBar_Void0(id self, SEL _cmd) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    if (!gDAITabBarViews) gDAITabBarViews = [NSHashTable weakObjectsHashTable];
    [gDAITabBarViews addObject:self];
    if ([DAIConfig shared].playbackHomeFullscreen) {
        DAIPApplyFullscreenStyleToTabBar((UIView *)self);
    }
}

static void DAI_Hook_TabBar_Bool1(id self, SEL _cmd, BOOL arg1) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, arg1);
    if (!gDAITabBarViews) gDAITabBarViews = [NSHashTable weakObjectsHashTable];
    [gDAITabBarViews addObject:self];
    if ([DAIConfig shared].playbackHomeFullscreen) {
        DAIPApplyFullscreenStyleToTabBar((UIView *)self);
    }
}

static void DAI_Hook_TabBarBgSubview_Layout(id self, SEL _cmd) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    if ([DAIConfig shared].playbackHomeFullscreen && [self isKindOfClass:[UIView class]]) {
        ((UIView *)self).hidden = YES;
        ((UIView *)self).alpha = 0.0;
    }
}

static void DAI_Hook_SetTabbarSnapshot(id self, SEL _cmd, id snap) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, snap);
    if ([DAIConfig shared].playbackHomeFullscreen && [snap isKindOfClass:[UIView class]]) {
        ((UIView *)snap).hidden = YES;
        ((UIView *)snap).alpha = 0.0;
    }
}

static void DAI_Hook_PlayerOrFeedView_SetFrame(id self, SEL _cmd, CGRect frame) {
    CGRect adj = DAIPFullscreenAdjustedFrame((UIView *)self, frame);
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, CGRect))orig)(self, _cmd, adj);
}

static void DAI_Hook_ProgressContainer_Layout(id self, SEL _cmd) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    if ([self isKindOfClass:[UIView class]]) {
        DAIPClearProgressBackingInView((UIView *)self);
    }
}

#pragma mark - 5. Pinch-to-Zoom Guard (AFDPinchZoomEventTracker + PureModePageCollectionView)

static void DAI_Hook_PinchZoomTracker(id self, SEL _cmd, id pureModeVC, BOOL isEnterPinch, BOOL isPinchTrans) {
    if ([DAIConfig shared].playbackPinchGuard && (isEnterPinch || isPinchTrans)) {
        return;
    }
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, id, BOOL, BOOL))orig)(self, _cmd, pureModeVC, isEnterPinch, isPinchTrans);
}

static BOOL DAI_Hook_PureModeGestureShouldBegin(id self, SEL _cmd, UIGestureRecognizer *gr) {
    if ([DAIConfig shared].playbackPinchGuard && [gr isKindOfClass:[UIPinchGestureRecognizer class]]) {
        return NO;
    }
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) return ((BOOL (*)(id, SEL, id))orig)(self, _cmd, gr);
    return YES;
}

static void DAI_Hook_FeedViewDidAppear_PinchGuard(id self, SEL _cmd, BOOL animated) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, animated);

    if ([self isKindOfClass:[UIViewController class]]) {
        UIView *v = ((UIViewController *)self).viewIfLoaded;
        if (v) {
            BOOL guardOn = [DAIConfig shared].playbackPinchGuard;
            for (UIGestureRecognizer *gr in v.gestureRecognizers) {
                if ([gr isKindOfClass:[UIPinchGestureRecognizer class]]) {
                    gr.enabled = !guardOn;
                }
            }
        }
    }
}

#pragma mark - Public API

@implementation DAIPlaybackEnhance

+ (void)install {
    if (gDAIPlaybackInstalled) return;
    gDAIPlaybackInstalled = YES;
    gDAIPlaybackHookLogs = [NSMutableArray array];
    gDAITabBarViews = [NSHashTable weakObjectsHashTable];
    gDAISpeedControllers = [NSHashTable weakObjectsHashTable];

    // 1. Auto-Play Next Video (Native iPhone AutoPlay Engine)
    Class autoMgr = NSClassFromString(@"AWEFeedIPhoneAutoPlayManager");
    if (autoMgr) {
        Class owner = nil;
        SEL s1 = NSSelectorFromString(@"isAutoPlayOpen");
        BOOL ok1 = DAIPSwizzleOwned(autoMgr, s1, 'B', "", (IMP)DAI_Hook_AutoPlayReturnYES_0, &owner);
        DAIPLogHook(@"自动连播", NSStringFromClass(owner ?: autoMgr), @"isAutoPlayOpen", ok1, DAIPMethodTypeDesc(autoMgr, s1));

        SEL s2 = NSSelectorFromString(@"autoPlayEnableWithReferString:");
        BOOL ok2 = DAIPSwizzleOwned(autoMgr, s2, 'B', "@", (IMP)DAI_Hook_AutoPlayReturnYES_1Obj, &owner);
        DAIPLogHook(@"自动连播", NSStringFromClass(owner ?: autoMgr), @"autoPlayEnableWithReferString:", ok2, DAIPMethodTypeDesc(autoMgr, s2));

        SEL s3 = NSSelectorFromString(@"getFeedIphoneAutoPlayState");
        char r3 = DAIPReturnTypeChar(autoMgr, s3);
        BOOL ok3 = NO;
        if (r3 == 'B' || r3 == 'c' || r3 == 'C') {
            ok3 = DAIPSwizzleOwned(autoMgr, s3, 'B', "", (IMP)DAI_Hook_AutoPlayReturnYES_0, &owner);
        } else if (r3 != '\0') {
            ok3 = DAIPSwizzleOwned(autoMgr, s3, 'q', "", (IMP)DAI_Hook_AutoPlayStateInt_0, &owner);
        }
        DAIPLogHook(@"自动连播", NSStringFromClass(owner ?: autoMgr), @"getFeedIphoneAutoPlayState", ok3, DAIPMethodTypeDesc(autoMgr, s3));
    } else {
        DAIPLogHook(@"自动连播", @"AWEFeedIPhoneAutoPlayManager", @"(class)", NO, @"未找到该类");
    }

    Class feedModSvc = NSClassFromString(@"AWEFeedModuleService");
    if (feedModSvc) {
        Class owner = nil;
        SEL s1 = NSSelectorFromString(@"hasIphoneAutoPlaySwitch");
        BOOL ok1 = DAIPSwizzleOwned(feedModSvc, s1, 'B', "", (IMP)DAI_Hook_AutoPlayReturnYES_0, &owner);
        DAIPLogHook(@"自动连播", NSStringFromClass(owner ?: feedModSvc), @"hasIphoneAutoPlaySwitch", ok1, DAIPMethodTypeDesc(feedModSvc, s1));

        SEL s2 = NSSelectorFromString(@"enableAutoPlayNextVideo");
        BOOL ok2 = DAIPSwizzleOwned(feedModSvc, s2, 'B', "", (IMP)DAI_Hook_AutoPlayReturnYES_0, &owner);
        DAIPLogHook(@"自动连播", NSStringFromClass(owner ?: feedModSvc), @"enableAutoPlayNextVideo", ok2, DAIPMethodTypeDesc(feedModSvc, s2));
    }

    Class detailAuto = NSClassFromString(@"AWEDetailFeedAutoNextContainer");
    if (detailAuto) {
        Class owner = nil;
        SEL s1 = NSSelectorFromString(@"isIphoneAutoPlayEnable");
        BOOL ok1 = DAIPSwizzleOwned(detailAuto, s1, 'B', "", (IMP)DAI_Hook_AutoPlayReturnYES_0, &owner);
        DAIPLogHook(@"自动连播", NSStringFromClass(owner ?: detailAuto), @"isIphoneAutoPlayEnable", ok1, DAIPMethodTypeDesc(detailAuto, s1));
    }

    // Auto-Play loop fallback on feed & player controllers
    NSInteger loopHooksCount = 0;
    for (NSString *clsName in @[@"AWEFeedTableViewController", @"AWEAwemeDetailTableViewController",
                                @"AWEDPlayerVideoController", @"AWEDPlayerVideoController_Merge",
                                @"AWEDPlayerViewController", @"AWEDPlayerViewController_Merge",
                                @"AWEDPlayerFeedPlayerViewController", @"AWEPlayVideoViewController"]) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        for (NSString *selName in @[@"videoControllerWillStartNextLoop:", @"playerWillStartNextLoop:", @"playerWillLoopPlaying:"]) {
            SEL sel = NSSelectorFromString(selName);
            if (DAISafeSwizzle(cls, sel, NO, 'v', "@", (IMP)DAI_Hook_PlayerWillLoop_1Obj) != NULL) {
                loopHooksCount++;
                DAIPLogHook(@"连播兜底", clsName, selName, YES, DAIPMethodTypeDesc(cls, sel));
            }
        }
    }
    if (loopHooksCount == 0) {
        DAIPLogHook(@"连播兜底", @"PlayerControllers", @"*Loop*", NO, @"未命中循环回调");
    }

    // 2. Default Playback Speed (AWEDPlayerSpeedController)
    Class speedCls = NSClassFromString(@"AWEDPlayerSpeedController");
    if (speedCls) {
        Class owner = nil;
        SEL sData = NSSelectorFromString(@"setData:");
        BOOL okData = DAIPSwizzleOwned(speedCls, sData, 'v', "@", (IMP)DAI_Hook_Speed_SetData, &owner);
        DAIPLogHook(@"默认倍速", NSStringFromClass(owner ?: speedCls), @"setData:", okData, DAIPMethodTypeDesc(speedCls, sData));

        SEL sPlay = NSSelectorFromString(@"onPlayerPlay:ifPlay:");
        BOOL okPlay = DAIPSwizzleOwned(speedCls, sPlay, 'v', "@B", (IMP)DAI_Hook_Speed_OnPlayerPlay, &owner);
        DAIPLogHook(@"默认倍速", NSStringFromClass(owner ?: speedCls), @"onPlayerPlay:ifPlay:", okPlay, DAIPMethodTypeDesc(speedCls, sPlay));

        SEL sAppear = NSSelectorFromString(@"viewWillAppear");
        BOOL okAppear = DAIPSwizzleOwned(speedCls, sAppear, 'v', "", (IMP)DAI_Hook_Speed_ViewWillAppear, &owner);
        DAIPLogHook(@"默认倍速", NSStringFromClass(owner ?: speedCls), @"viewWillAppear", okAppear, DAIPMethodTypeDesc(speedCls, sAppear));
    } else {
        DAIPLogHook(@"默认倍速", @"AWEDPlayerSpeedController", @"(class)", NO, @"未找到该类");
    }

    // 3. Smart Recommend Feed Filters (AWEHotListDataController)
    Class hotCls = NSClassFromString(@"AWEHotListDataController");
    if (hotCls) {
        Class owner = nil;
        SEL sRef = NSSelectorFromString(@"_refreshDataSourceWithArray:cleanRefresh:requestId:");
        char rRef = DAIPReturnTypeChar(hotCls, sRef);
        BOOL okRef = NO;
        if (rRef == 'v') {
            okRef = DAIPSwizzleOwned(hotCls, sRef, 'v', "@B@", (IMP)DAI_Hook_HotRefresh_Void, &owner);
        } else if (rRef == '@') {
            okRef = DAIPSwizzleOwned(hotCls, sRef, '@', "@B@", (IMP)DAI_Hook_HotRefresh_Obj, &owner);
        }
        DAIPLogHook(@"推荐过滤", NSStringFromClass(owner ?: hotCls), @"_refreshDataSourceWithArray:cleanRefresh:requestId:", okRef, DAIPMethodTypeDesc(hotCls, sRef));

        SEL sMore = NSSelectorFromString(@"_loadmoreDataSourceWithArray:requestId:");
        char rMore = DAIPReturnTypeChar(hotCls, sMore);
        BOOL okMore = NO;
        if (rMore == 'v') {
            okMore = DAIPSwizzleOwned(hotCls, sMore, 'v', "@@", (IMP)DAI_Hook_HotLoadMore_Void, &owner);
        } else if (rMore == '@') {
            okMore = DAIPSwizzleOwned(hotCls, sMore, '@', "@@", (IMP)DAI_Hook_HotLoadMore_Obj, &owner);
        }
        DAIPLogHook(@"推荐过滤", NSStringFromClass(owner ?: hotCls), @"_loadmoreDataSourceWithArray:requestId:", okMore, DAIPMethodTypeDesc(hotCls, sMore));
    } else {
        DAIPLogHook(@"推荐过滤", @"AWEHotListDataController", @"(class)", NO, @"未找到该类");
    }

    // 4. Immersive Fullscreen (Recursion-Safe: TabBar subviews hidden/alpha + TTPlayerView setFrame: + Progress backing)
    Class tabCls = NSClassFromString(@"AWENormalModeTabBar");
    if (tabCls) {
        Class owner = nil;
        for (NSString *sName in @[@"layoutSubviews", @"didMoveToWindow", @"p_setupUI", @"p_initBackgroundView", @"p_loadSkinContainerView"]) {
            SEL sel = NSSelectorFromString(sName);
            if (DAIPSwizzleOwned(tabCls, sel, 'v', "", (IMP)DAI_Hook_TabBar_Void0, &owner)) {
                DAIPLogHook(@"沉浸全屏·底栏", NSStringFromClass(owner ?: tabCls), sName, YES, DAIPMethodTypeDesc(tabCls, sel));
            }
        }
        for (NSString *sName in @[@"setBackgroundImagesHidden:", @"setCompactBGColorFill:"]) {
            SEL sel = NSSelectorFromString(sName);
            if (DAIPSwizzleOwned(tabCls, sel, 'v', "B", (IMP)DAI_Hook_TabBar_Bool1, &owner)) {
                DAIPLogHook(@"沉浸全屏·底栏", NSStringFromClass(owner ?: tabCls), sName, YES, DAIPMethodTypeDesc(tabCls, sel));
            }
        }
    } else {
        DAIPLogHook(@"沉浸全屏·底栏", @"AWENormalModeTabBar", @"(class)", NO, @"未找到该类");
    }

    for (NSString *bgClsName in @[@"AWENormalModeTabBarBlurView", @"AWETabBarSkinContainerView"]) {
        Class bgCls = NSClassFromString(bgClsName);
        if (!bgCls) continue;
        Class owner = nil;
        if (DAIPSwizzleOwned(bgCls, @selector(layoutSubviews), 'v', "", (IMP)DAI_Hook_TabBarBgSubview_Layout, &owner)) {
            DAIPLogHook(@"沉浸全屏·底栏", NSStringFromClass(owner ?: bgCls), @"layoutSubviews", YES, DAIPMethodTypeDesc(bgCls, @selector(layoutSubviews)));
        }
    }

    // Layer 4B: Video Surface Frame Extension (ONLY via setFrame: — zero layoutSubviews frame recursion!)
    for (NSString *surfName in @[@"TTPlayerView", @"TTPlayerView2", @"TVLPlayerView"]) {
        Class sCls = NSClassFromString(surfName);
        if (!sCls) continue;
        BOOL okFrame = (DAISafeSwizzle(sCls, @selector(setFrame:), NO, 'v', "R", (IMP)DAI_Hook_PlayerOrFeedView_SetFrame) != NULL);
        if (okFrame) {
            DAIPLogHook(@"沉浸全屏·画面", surfName, @"setFrame:", YES, @"安全全屏延伸");
        }
    }

    Class feedTabSnapCls = NSClassFromString(@"AWEFeedTableViewController");
    if (feedTabSnapCls) {
        Class owner = nil;
        SEL sSnap = NSSelectorFromString(@"setTabbarSnapshotView:");
        if (DAIPSwizzleOwned(feedTabSnapCls, sSnap, 'v', "@", (IMP)DAI_Hook_SetTabbarSnapshot, &owner)) {
            DAIPLogHook(@"沉浸全屏·底栏", NSStringFromClass(owner ?: feedTabSnapCls), @"setTabbarSnapshotView:", YES, DAIPMethodTypeDesc(feedTabSnapCls, sSnap));
        }
    }

    // Layer 4C: Progress Bar Backing Transparency
    for (NSString *progName in @[@"AWEDPlayerProgressContainerView", @"AWEPlayInteractionProgressContainerView"]) {
        Class pCls = NSClassFromString(progName);
        if (!pCls) continue;
        Class owner = nil;
        if (DAIPSwizzleOwned(pCls, @selector(layoutSubviews), 'v', "", (IMP)DAI_Hook_ProgressContainer_Layout, &owner)) {
            DAIPLogHook(@"沉浸全屏·进度条", NSStringFromClass(owner ?: pCls), @"layoutSubviews", YES, DAIPMethodTypeDesc(pCls, @selector(layoutSubviews)));
        }
    }

    // 5. Pinch-to-Zoom Guard (AFDPinchZoomEventTracker + PureModePageCollectionView + Feed VC)
    Class pinchTracker = NSClassFromString(@"AFDPinchZoomEventTracker");
    if (pinchTracker) {
        Class owner = nil;
        SEL sCfg = NSSelectorFromString(@"configWithPureModeVC:isEnterPinchView:isPinchTransition:");
        BOOL okCfg = DAIPSwizzleOwned(pinchTracker, sCfg, 'v', "@BB", (IMP)DAI_Hook_PinchZoomTracker, &owner);
        DAIPLogHook(@"防双指清屏", NSStringFromClass(owner ?: pinchTracker), @"configWithPureModeVC:isEnterPinchView:isPinchTransition:", okCfg, DAIPMethodTypeDesc(pinchTracker, sCfg));
    } else {
        DAIPLogHook(@"防双指清屏", @"AFDPinchZoomEventTracker", @"(class)", NO, @"未找到该类");
    }

    Class pureCol = NSClassFromString(@"AWEFeedPlayControlImpl.PureModePageCollectionView")
                 ?: NSClassFromString(@"_TtC22AWEFeedPlayControlImpl26PureModePageCollectionView");
    if (pureCol) {
        Class owner = nil;
        SEL sGR = NSSelectorFromString(@"gestureRecognizerShouldBegin:");
        BOOL okGR = DAIPSwizzleOwned(pureCol, sGR, 'B', "@", (IMP)DAI_Hook_PureModeGestureShouldBegin, &owner);
        DAIPLogHook(@"防双指清屏", NSStringFromClass(owner ?: pureCol), @"gestureRecognizerShouldBegin:", okGR, DAIPMethodTypeDesc(pureCol, sGR));
    }

    Class feedVCCls = NSClassFromString(@"AWEFeedTableViewController");
    if (feedVCCls) {
        Class owner = nil;
        SEL sApp = @selector(viewDidAppear:);
        BOOL okApp = DAIPSwizzleOwned(feedVCCls, sApp, 'v', "B", (IMP)DAI_Hook_FeedViewDidAppear_PinchGuard, &owner);
        DAIPLogHook(@"防双指清屏", NSStringFromClass(owner ?: feedVCCls), @"viewDidAppear:", okApp, DAIPMethodTypeDesc(feedVCCls, sApp));
    }
}

+ (void)syncLiveUIWithConfig {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIView *tb in [gDAITabBarViews allObjects]) {
            DAIPApplyFullscreenStyleToTabBar(tb);
            [tb setNeedsLayout];
        }
        // Scan active key window for AWENormalModeTabBar, AWEFeedTableView, TTPlayerView, ProgressContainer
        Class tabCls = NSClassFromString(@"AWENormalModeTabBar");
        Class feedTableCls = NSClassFromString(@"AWEFeedTableView");
        Class ttPlayerCls = NSClassFromString(@"TTPlayerView");
        Class ttPlayer2Cls = NSClassFromString(@"TTPlayerView2");
        Class prog1Cls = NSClassFromString(@"AWEDPlayerProgressContainerView");
        Class prog2Cls = NSClassFromString(@"AWEPlayInteractionProgressContainerView");
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (win) {
            NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:win];
            while (queue.count > 0) {
                UIView *cur = queue.firstObject;
                [queue removeObjectAtIndex:0];
                if (tabCls && [cur isKindOfClass:tabCls]) {
                    [gDAITabBarViews addObject:cur];
                    DAIPApplyFullscreenStyleToTabBar(cur);
                    [cur setNeedsLayout];
                } else if ((feedTableCls && [cur isKindOfClass:feedTableCls]) ||
                           (ttPlayerCls && [cur isKindOfClass:ttPlayerCls]) ||
                           (ttPlayer2Cls && [cur isKindOfClass:ttPlayer2Cls])) {
                    if ([DAIConfig shared].playbackHomeFullscreen) {
                        DAIPExtendViewAndAncestorsForFullscreen(cur);
                    }
                    [cur setNeedsLayout];
                } else if ((prog1Cls && [cur isKindOfClass:prog1Cls]) ||
                           (prog2Cls && [cur isKindOfClass:prog2Cls])) {
                    DAIPClearProgressBackingInView(cur);
                }
                if (cur.subviews.count > 0) {
                    [queue addObjectsFromArray:cur.subviews];
                }
            }
        }
        // Re-apply default speed to active speed controllers
        double rate = [DAIConfig shared].playbackDefaultRate;
        for (id sc in [gDAISpeedControllers allObjects]) {
            DAIPApplyRateToTarget(sc, rate);
            id pc = DAIPKVC(sc, @"playerController");
            if (pc) DAIPApplyRateToTarget(pc, rate);
        }
    });
}

+ (NSString *)summaryTextForCurrentConfig {
    DAIConfig *cfg = [DAIConfig shared];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (cfg.playbackAutoPlayNext) [parts addObject:@"连播"];
    if (fabs(cfg.playbackDefaultRate - 1.0) > 0.05) {
        [parts addObject:[NSString stringWithFormat:@"%.2gx", cfg.playbackDefaultRate]];
    }
    if (cfg.playbackHomeFullscreen) [parts addObject:@"透明底栏"];
    if (cfg.playbackPinchGuard) [parts addObject:@"防清屏"];
    if (cfg.playbackFilterAds) [parts addObject:@"去广告"];
    if (cfg.playbackFilterLive) [parts addObject:@"去直播"];
    if (cfg.playbackLowLikesMin > 0) [parts addObject:[NSString stringWithFormat:@"<%ld赞", (long)cfg.playbackLowLikesMin]];
    return parts.count > 0 ? [parts componentsJoinedByString:@" · "] : @"全部关闭";
}

+ (NSString *)hookDiagnosticReport {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"虎渐渐抖音助手 v%@ · 播放增强挂载自检\n", [DAIConfig pluginVersion]];
    [out appendString:@"====================================\n"];
    [out appendFormat:@"当前启用项：%@\n", [self summaryTextForCurrentConfig]];
    [out appendFormat:@"已检测 Hook 节点：%lu 项\n\n", (unsigned long)gDAIPlaybackHookLogs.count];
    for (NSString *line in gDAIPlaybackHookLogs) {
        [out appendFormat:@"%@\n", line];
    }
    [out appendString:@"\n说明：✅ 表示 40.6.0 运行时方法签名完全匹配并已生效；⚪ 表示该类未命中（若同类已有 ✅ 兜底则功能照常生效）。"];
    return out;
}

@end
