#import "DAIJokerProfile.h"
#import "DAIConfig.h"
#import "DAITheme.h"
#import "DAIVideoExtractor.h"
#import "DAISafeHook.h"
#import "DAILongPressInjector.h"
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Target Snapshot Model

@interface DAIJokerTarget : NSObject
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *secUid;
@property (nonatomic, copy) NSString *nickname;
@property (nonatomic, copy) NSString *uniqueId;
@property (nonatomic, copy) NSString *signatureText;
@property (nonatomic, copy) NSString *avatarURL;
@property (nonatomic, assign) long long totalFavorited;
@property (nonatomic, assign) long long followingCount;
@property (nonatomic, assign) long long followerCount;
@property (nonatomic, assign) long long awemeCount;
@property (nonatomic, strong, nullable) id rawTargetUserModel;
@property (nonatomic, strong, nullable) id displayUserModel;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
@end

@implementation DAIJokerTarget
- (NSDictionary *)toDictionary {
    return @{
        @"uid": self.uid ?: @"",
        @"secUid": self.secUid ?: @"",
        @"nickname": self.nickname ?: @"",
        @"uniqueId": self.uniqueId ?: @"",
        @"signatureText": self.signatureText ?: @"",
        @"avatarURL": self.avatarURL ?: @"",
        @"totalFavorited": @(self.totalFavorited),
        @"followingCount": @(self.followingCount),
        @"followerCount": @(self.followerCount),
        @"awemeCount": @(self.awemeCount)
    };
}
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    NSString *nick = dict[@"nickname"];
    if (![nick isKindOfClass:[NSString class]] || nick.length == 0) return nil;
    DAIJokerTarget *t = [[DAIJokerTarget alloc] init];
    t.uid = [dict[@"uid"] isKindOfClass:[NSString class]] ? dict[@"uid"] : @"";
    t.secUid = [dict[@"secUid"] isKindOfClass:[NSString class]] ? dict[@"secUid"] : @"";
    t.nickname = nick;
    t.uniqueId = [dict[@"uniqueId"] isKindOfClass:[NSString class]] ? dict[@"uniqueId"] : @"";
    t.signatureText = [dict[@"signatureText"] isKindOfClass:[NSString class]] ? dict[@"signatureText"] : @"";
    t.avatarURL = [dict[@"avatarURL"] isKindOfClass:[NSString class]] ? dict[@"avatarURL"] : @"";
    t.totalFavorited = [dict[@"totalFavorited"] longLongValue];
    t.followingCount = [dict[@"followingCount"] longLongValue];
    t.followerCount = [dict[@"followerCount"] longLongValue];
    t.awemeCount = [dict[@"awemeCount"] longLongValue];
    return t;
}
@end

#pragma mark - Global Runtime State (Safe Method-Keyed Swizzle Table)

static NSString * const kDAIJokerTargetKey = @"dai_joker_saved_target_v32";
static const char kDAIAssocIsMyHomeWorkDCKey = 0;
static const char kDAIAssocNavTitlePatchedKey = 0;
static DAIJokerTarget *gActiveJokerTarget = nil;
static NSString *gAppliedTargetUIDOnHomeVC = nil; // tracks which uid is currently loaded in "我" works grid
static BOOL gJokerHooksInstalled = NO;
static BOOL gProgrammaticRefresh = NO;
static __weak UIViewController *gLastHomeVC = nil;
static __weak UIViewController *gLastOtherProfileVC = nil;
static UIButton *gQuickJokerButton = nil;
static NSMutableSet<NSString *> *gHookedWorkDCClasses = nil;

// All swizzles in DAIJokerProfile go through strict ABI-verified DAISafeSwizzle!
static IMP gOrig_VCViewDidAppear = NULL;
static IMP gOrig_VCViewWillDisappear = NULL;
static IMP gOrig_PullRefreshWithType = NULL;
static IMP gOrig_PullScrollWillEndDragging = NULL;
static IMP gOrig_PlayCountDescObj = NULL;
static IMP gOrig_PlayCountDescInt = NULL;
static IMP gOrig_WorkCellConfig = NULL;

#pragma mark - Helpers (Verified against Douyin 40.6.0 / DY778)

static id DAIJokerKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static void DAIJokerSafeSetKVC(id obj, NSString *key, id value) {
    if (!obj || key.length == 0 || !value) return;
    NSString *setterName = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
    if (![obj respondsToSelector:NSSelectorFromString(setterName)]) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {}
}

static NSString *DAIJokerStr(id v) {
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}

static NSString *DAIJokerExtractURL(id obj) {
    if (!obj) return @"";
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj hasPrefix:@"http"] ? obj : @"";
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSArray *list = obj[@"url_list"];
        if ([list isKindOfClass:[NSArray class]] && list.count > 0 && [list.firstObject isKindOfClass:[NSString class]]) {
            return list.firstObject;
        }
    }
    for (NSString *k in @[@"originURLList", @"URLList", @"urlList"]) {
        id list = DAIJokerKVC(obj, k);
        if ([list isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)list) {
                if ([item isKindOfClass:[NSString class]] && [(NSString *)item hasPrefix:@"http"]) {
                    return (NSString *)item;
                }
            }
        }
    }
    return @"";
}

static NSString *DAIJokerFormatCount(long long n) {
    if (n >= 100000000) return [NSString stringWithFormat:@"%.1f亿", (double)n / 100000000.0];
    if (n >= 10000) return [NSString stringWithFormat:@"%.1f万", (double)n / 10000.0];
    return [NSString stringWithFormat:@"%lld", MAX(0, n)];
}

static void DAIJokerShowToast(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (!win) return;
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = msg;
        lbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
        lbl.textColor = [UIColor whiteColor];
        lbl.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.90];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.numberOfLines = 0;
        lbl.layer.cornerRadius = 12;
        lbl.clipsToBounds = YES;
        CGSize sz = [lbl sizeThatFits:CGSizeMake(win.bounds.size.width - 64, 120)];
        CGFloat w = MIN(win.bounds.size.width - 40, sz.width + 28);
        CGFloat h = sz.height + 18;
        lbl.frame = CGRectMake((win.bounds.size.width - w) * 0.5, win.safeAreaInsets.top + 64, w, h);
        lbl.alpha = 0;
        [win addSubview:lbl];
        [UIView animateWithDuration:0.2 animations:^{ lbl.alpha = 1; } completion:^(BOOL f) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.25 animations:^{ lbl.alpha = 0; } completion:^(BOOL f2) {
                    [lbl removeFromSuperview];
                }];
            });
        }];
    });
}

static id DAIRealCurrentLoginUser(void) {
    NSArray<NSString *> *clsNames = @[@"AWEUserService", @"DYUserServiceImp", @"AWEAccountManager", @"IESLiveUserServiceImpl"];
    NSArray<NSString *> *singletonSels = @[@"sharedService", @"sharedInstance", @"defaultService", @"sharedManager", @"defaultManager"];
    NSArray<NSString *> *userSels = @[@"currentLoginUser", @"currentUser", @"user"];

    for (NSString *cn in clsNames) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        for (NSString *ss in singletonSels) {
            SEL s = NSSelectorFromString(ss);
            if (![cls respondsToSelector:s]) continue;
            id inst = nil;
            @try { inst = ((id (*)(id, SEL))objc_msgSend)(cls, s); } @catch (NSException *e) {}
            if (!inst) continue;
            for (NSString *us in userSels) {
                id u = DAIJokerKVC(inst, us);
                if (u && DAIJokerStr(DAIJokerKVC(u, @"userID")).length > 0) {
                    return u;
                }
            }
        }
    }
    return nil;
}

static NSString *DAIRealCurrentUID(void) {
    return DAIJokerStr(DAIJokerKVC(DAIRealCurrentLoginUser(), @"userID"));
}

static NSString *DAIRealCurrentSecUID(void) {
    return DAIJokerStr(DAIJokerKVC(DAIRealCurrentLoginUser(), @"secUserID"));
}

static BOOL DAIIsOtherProfileVC(id obj) {
    if (!obj) return NO;
    NSString *cn = NSStringFromClass([obj class]);
    return ([cn isEqualToString:@"AWEUserDetailViewControllerV2"] ||
            [cn isEqualToString:@"AWEUserDetailViewController"] ||
            [cn containsString:@"UserDetailViewController"]);
}

static BOOL DAIIsProfileLikeVC(id obj) {
    if (!obj) return NO;
    NSString *cn = NSStringFromClass([obj class]);
    return ([cn isEqualToString:@"AWEUserHomeViewControllerV2"] ||
            [cn isEqualToString:@"AWEUserHomeViewController"] ||
            [cn containsString:@"UserHomeViewController"] ||
            [cn containsString:@"MyProfile"] ||
            DAIIsOtherProfileVC(obj));
}

/// Strict guard: returns YES ONLY for the user's own "我" root profile tab VC, NEVER for pushed other-user profiles!
static BOOL DAIIsStrictlyMyHomeVC(id obj) {
    if (!obj) return NO;
    if (DAIIsOtherProfileVC(obj)) return NO;
    NSString *cn = NSStringFromClass([obj class]);
    BOOL nameLooksHome = ([cn isEqualToString:@"AWEUserHomeViewControllerV2"] ||
                          [cn isEqualToString:@"AWEUserHomeViewController"] ||
                          [cn containsString:@"UserHomeViewController"] ||
                          [cn containsString:@"MyProfile"]);
    if (!nameLooksHome) return NO;

    // 1. Check explicit isCurrentUser / isMine flags on self or its pageContext
    id pageCtx = DAIJokerKVC(obj, @"pageContext") ?: DAIJokerKVC(obj, @"context");
    for (id targetObj in (pageCtx ? @[pageCtx, obj] : @[obj])) {
        id f1 = DAIJokerKVC(targetObj, @"isCurrentUser");
        if ([f1 respondsToSelector:@selector(boolValue)] && ![f1 boolValue]) return NO;
        id f2 = DAIJokerKVC(targetObj, @"isMine");
        if ([f2 respondsToSelector:@selector(boolValue)] && ![f2 boolValue]) return NO;
    }

    // 2. If this VC is pushed on a navigation stack (not root) OR lives inside a UserDetailVC, it's an OTHER user's profile!
    if ([obj isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)obj;
        if (vc.navigationController) {
            NSArray *stack = vc.navigationController.viewControllers;
            if (stack.count > 1 && stack.firstObject != vc) {
                return NO;
            }
        }
        UIViewController *p = vc.parentViewController;
        NSInteger hops = 0;
        while (p && hops < 8) {
            if (DAIIsOtherProfileVC(p)) return NO;
            if (p.navigationController) {
                NSArray *pStack = p.navigationController.viewControllers;
                if (pStack.count > 1 && pStack.firstObject != p && ![NSStringFromClass([p class]) containsString:@"TabBar"]) {
                    return NO;
                }
            }
            p = p.parentViewController;
            hops++;
        }
    }
    return YES;
}

static BOOL DAIIsHomeVC(id obj) {
    return DAIIsStrictlyMyHomeVC(obj);
}

static BOOL DAIIsUserMatchingRealMe(id userObj) {
    if (!userObj) return YES; // unknown/nil -> rely on VC/context checks
    NSString *realUID = DAIRealCurrentUID();
    NSString *uID = DAIJokerStr(DAIJokerKVC(userObj, @"userID"));
    if (realUID.length > 0 && uID.length > 0) {
        return [uID isEqualToString:realUID];
    }
    id isMeFlag = DAIJokerKVC(userObj, @"isMe");
    if ([isMeFlag respondsToSelector:@selector(boolValue)]) {
        return [isMeFlag boolValue];
    }
    return YES;
}

static BOOL DAIViewBelongsToHomeVC(UIView *view) {
    UIResponder *r = view;
    NSInteger hops = 0;
    while (r && hops < 28) {
        if ([r isKindOfClass:[UIViewController class]]) {
            if (DAIIsOtherProfileVC(r)) return NO;
            if (DAIIsStrictlyMyHomeVC(r)) return YES;
            if (DAIIsProfileLikeVC(r)) return NO;
        }
        r = r.nextResponder;
        hops++;
    }
    return NO;
}

/// Build display model for "我" by cloning REAL ME as the structural base (keeps genuine "我" button/tab/layout flags, ZERO "编辑资料/添加朋友" overlap!),
/// and ONLY painting the target's visual display fields onto it.
static id DAIBuildDisplayUserModel(DAIJokerTarget *target) {
    if (!target) return nil;
    id realMe = DAIRealCurrentLoginUser();
    NSString *realUID = DAIJokerStr(DAIJokerKVC(realMe, @"userID"));
    NSString *realSecUID = DAIJokerStr(DAIJokerKVC(realMe, @"secUserID"));

    Class userCls = NSClassFromString(@"AWEUserModel");
    if (!userCls) return realMe ?: target.rawTargetUserModel;

    id display = nil;
    // CRITICAL: Clone realMe FIRST so all self-profile UI flags (编辑资料/layout/tabs) stay 100% genuine "我"!
    if (realMe && [realMe respondsToSelector:@selector(copyWithZone:)]) {
        @try { display = [realMe copy]; } @catch (NSException *e) { display = nil; }
    }
    if (!display) {
        @try { display = [[userCls alloc] init]; } @catch (NSException *e) { display = nil; }
        if (!display) return realMe ?: target.rawTargetUserModel;
    }

    id src = target.rawTargetUserModel;
    if (src) {
        NSArray<NSString *> *visualKeys = @[
            @"nickname", @"signature", @"uniqueID", @"uniqueId", @"shortID", @"customID", @"uniqueIDForShow",
            @"avatarLarger", @"avatarMedium", @"avatarThumb", @"avatar168", @"avatar300",
            @"coverURL", @"coverUrls", @"whiteCoverUrl", @"roomCover", @"coverAndHeadImageInfo", @"profileCover", @"dynamicCover",
            @"totalFavorited", @"favoritedCount", @"praiseCount",
            @"followingCount", @"followCount", @"followerCount", @"fansCount",
            @"awemeCount", @"favoritingCount", @"collectCount", @"dongtaiCount",
            @"customVerify", @"enterpriseVerifyReason", @"verificationType",
            @"ipLocation", @"city", @"province", @"country", @"gender", @"birthday", @"schoolName",
            @"constellation", @"signatureExtra", @"accountCertInfo"
        ];
        for (NSString *k in visualKeys) {
            id v = DAIJokerKVC(src, k);
            if (v) DAIJokerSafeSetKVC(display, k, v);
        }
    } else {
        DAIJokerSafeSetKVC(display, @"nickname", target.nickname);
        DAIJokerSafeSetKVC(display, @"signature", target.signatureText);
        if (target.uniqueId.length > 0) {
            DAIJokerSafeSetKVC(display, @"uniqueID", target.uniqueId);
            DAIJokerSafeSetKVC(display, @"shortID", target.uniqueId);
        }
        DAIJokerSafeSetKVC(display, @"totalFavorited", @(target.totalFavorited));
        DAIJokerSafeSetKVC(display, @"favoritedCount", @(target.totalFavorited));
        DAIJokerSafeSetKVC(display, @"followingCount", @(target.followingCount));
        DAIJokerSafeSetKVC(display, @"followerCount", @(target.followerCount));
        DAIJokerSafeSetKVC(display, @"awemeCount", @(target.awemeCount));
        if (target.avatarURL.length > 0) {
            Class urlModelCls = NSClassFromString(@"AWEURLModel");
            if (urlModelCls) {
                id um = [[urlModelCls alloc] init];
                DAIJokerSafeSetKVC(um, @"originURLList", @[target.avatarURL]);
                DAIJokerSafeSetKVC(um, @"URLList", @[target.avatarURL]);
                DAIJokerSafeSetKVC(display, @"avatarLarger", um);
                DAIJokerSafeSetKVC(display, @"avatarMedium", um);
                DAIJokerSafeSetKVC(display, @"avatarThumb", um);
            }
        }
    }

    if (realUID.length > 0) DAIJokerSafeSetKVC(display, @"userID", realUID);
    if (realSecUID.length > 0) DAIJokerSafeSetKVC(display, @"secUserID", realSecUID);
    DAIJokerSafeSetKVC(display, @"isMe", @YES);
    DAIJokerSafeSetKVC(display, @"followStatus", @(0));
    DAIJokerSafeSetKVC(display, @"followerStatus", @(0));
    return display;
}

static DAIJokerTarget *DAITargetFromUserModel(id userObj) {
    if (!userObj) return nil;
    NSString *nick = DAIJokerStr(DAIJokerKVC(userObj, @"nickname"));
    NSString *uid = DAIJokerStr(DAIJokerKVC(userObj, @"userID"));
    if (nick.length == 0 && uid.length == 0) return nil;
    DAIJokerTarget *t = [[DAIJokerTarget alloc] init];
    t.uid = uid;
    t.secUid = DAIJokerStr(DAIJokerKVC(userObj, @"secUserID"));
    t.nickname = nick.length > 0 ? nick : @"抖音用户";
    NSString *uShow = DAIJokerStr(DAIJokerKVC(userObj, @"uniqueIDForShow"));
    NSString *uId = DAIJokerStr(DAIJokerKVC(userObj, @"uniqueID"));
    NSString *uId2 = DAIJokerStr(DAIJokerKVC(userObj, @"uniqueId"));
    NSString *sId = DAIJokerStr(DAIJokerKVC(userObj, @"shortID"));
    t.uniqueId = uShow.length > 0 ? uShow : (uId.length > 0 ? uId : (uId2.length > 0 ? uId2 : sId));
    t.signatureText = DAIJokerStr(DAIJokerKVC(userObj, @"signature"));
    t.avatarURL = DAIJokerExtractURL(DAIJokerKVC(userObj, @"avatarLarger") ?: DAIJokerKVC(userObj, @"avatarMedium") ?: DAIJokerKVC(userObj, @"avatarThumb"));
    t.totalFavorited = [DAIJokerKVC(userObj, @"totalFavorited") longLongValue] ?: [DAIJokerKVC(userObj, @"favoritedCount") longLongValue];
    t.followingCount = [DAIJokerKVC(userObj, @"followingCount") longLongValue] ?: [DAIJokerKVC(userObj, @"followCount") longLongValue];
    t.followerCount = [DAIJokerKVC(userObj, @"followerCount") longLongValue] ?: [DAIJokerKVC(userObj, @"fansCount") longLongValue];
    t.awemeCount = [DAIJokerKVC(userObj, @"awemeCount") longLongValue];
    t.rawTargetUserModel = userObj;
    t.displayUserModel = DAIBuildDisplayUserModel(t);
    return t;
}

static DAIJokerTarget *DAITargetFromJSONUserDict(NSDictionary *u, id _Nullable parsedModel) {
    if (![u isKindOfClass:[NSDictionary class]]) return nil;
    NSString *nick = DAIJokerStr(u[@"nickname"]);
    NSString *uid = DAIJokerStr(u[@"uid"]);
    if (nick.length == 0 && uid.length == 0) return nil;
    DAIJokerTarget *t = [[DAIJokerTarget alloc] init];
    t.uid = uid;
    t.secUid = DAIJokerStr(u[@"sec_uid"]);
    t.nickname = nick.length > 0 ? nick : @"抖音用户";
    NSString *uniq = DAIJokerStr(u[@"unique_id"]);
    NSString *sh = DAIJokerStr(u[@"short_id"]);
    t.uniqueId = uniq.length > 0 ? uniq : sh;
    t.signatureText = DAIJokerStr(u[@"signature"]);
    t.avatarURL = DAIJokerExtractURL(u[@"avatar_larger"] ?: u[@"avatar_medium"] ?: u[@"avatar_thumb"]);
    t.totalFavorited = [u[@"total_favorited"] longLongValue];
    t.followingCount = [u[@"following_count"] longLongValue];
    t.followerCount = [u[@"follower_count"] longLongValue];
    t.awemeCount = [u[@"aweme_count"] longLongValue];
    t.rawTargetUserModel = parsedModel;
    t.displayUserModel = DAIBuildDisplayUserModel(t);
    return t;
}

static id DAIExtractUserModelFromVC(UIViewController *vc) {
    if (!vc) return nil;
    for (NSString *k in @[@"user", @"userModel", @"userForTabVC", @"currentUser", @"author"]) {
        id u = DAIJokerKVC(vc, k);
        if (u && (DAIJokerStr(DAIJokerKVC(u, @"userID")).length > 0 || DAIJokerStr(DAIJokerKVC(u, @"nickname")).length > 0)) {
            return u;
        }
    }
    for (UIViewController *child in vc.childViewControllers) {
        for (NSString *k in @[@"user", @"userModel", @"currentUser"]) {
            id u = DAIJokerKVC(child, k);
            if (u && (DAIJokerStr(DAIJokerKVC(u, @"userID")).length > 0 || DAIJokerStr(DAIJokerKVC(u, @"nickname")).length > 0)) {
                return u;
            }
        }
    }
    id ctx = DAIJokerKVC(vc, @"context") ?: DAIJokerKVC(vc, @"pageContext") ?: DAIJokerKVC(vc, @"viewModel");
    if (ctx) {
        for (NSString *k in @[@"user", @"userModel", @"author"]) {
            id u = DAIJokerKVC(ctx, k);
            if (u && DAIJokerStr(DAIJokerKVC(u, @"userID")).length > 0) return u;
        }
    }
    return nil;
}

#pragma mark - Douyin Native Network Helper (Read-only calls, NEVER swizzles global network!)

static void DAIAWENetworkGet(NSString *urlString, NSDictionary *params, Class _Nullable modelClass, void (^completion)(id _Nullable modelOrJSON, NSError * _Nullable err)) {
    Class netCls = NSClassFromString(@"AWENetworkService");
    if (netCls) {
        if (modelClass) {
            SEL selModel = NSSelectorFromString(@"getWithURLString:params:modelClass:completion:");
            if ([netCls respondsToSelector:selModel]) {
                @try {
                    ((id (*)(id, SEL, NSString *, NSDictionary *, Class, void (^)(id, NSError *)))objc_msgSend)(
                        netCls, selModel, urlString, params, modelClass, ^(id resp, NSError *err) {
                            if (completion) completion(resp, err);
                        });
                    return;
                } @catch (NSException *e) {}
            }
        }
        SEL selJson = NSSelectorFromString(@"getWithURLString:params:completion:");
        if ([netCls respondsToSelector:selJson]) {
            @try {
                ((id (*)(id, SEL, NSString *, NSDictionary *, void (^)(id, NSError *)))objc_msgSend)(
                    netCls, selJson, urlString, params, ^(id resp, NSError *err) {
                        if (completion) completion(resp, err);
                    });
                return;
            } @catch (NSException *e) {}
        }
    }

    NSURLComponents *comps = [NSURLComponents componentsWithString:urlString];
    NSMutableArray<NSURLQueryItem *> *qItems = [NSMutableArray array];
    for (NSString *k in params) {
        [qItems addObject:[NSURLQueryItem queryItemWithName:k value:[NSString stringWithFormat:@"%@", params[k]]]];
    }
    comps.queryItems = qItems;
    if (!comps.URL) {
        if (completion) completion(nil, [NSError errorWithDomain:@"DAIJoker" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"无效请求地址"}]);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comps.URL];
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)" forHTTPHeaderField:@"User-Agent"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || data.length == 0) {
            if (completion) completion(nil, err);
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (completion) completion(json, nil);
    }] resume];
}

#pragma mark - Native Profile & Works Reload Helpers (Zero Global Network Swizzle!)

static UIViewController *DAIFindHomeVCInHierarchy(UIViewController *vc) {
    if (!vc) return nil;
    if (DAIIsHomeVC(vc)) return vc;
    if ([vc isKindOfClass:[UITabBarController class]]) {
        for (UIViewController *c in [(UITabBarController *)vc viewControllers]) {
            UIViewController *hit = DAIFindHomeVCInHierarchy(c);
            if (hit) return hit;
        }
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *c in [(UINavigationController *)vc viewControllers]) {
            UIViewController *hit = DAIFindHomeVCInHierarchy(c);
            if (hit) return hit;
        }
    }
    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *hit = DAIFindHomeVCInHierarchy(c);
        if (hit) return hit;
    }
    if (vc.presentedViewController) {
        UIViewController *hit = DAIFindHomeVCInHierarchy(vc.presentedViewController);
        if (hit) return hit;
    }
    return nil;
}

static void DAIStampTargetIdentityOnWorkDC(id dc, BOOL jokerActive) {
    if (!dc) return;
    NSString *useUID = (jokerActive && gActiveJokerTarget.uid.length > 0) ? gActiveJokerTarget.uid : DAIRealCurrentUID();
    NSString *useSecUID = (jokerActive && gActiveJokerTarget.secUid.length > 0) ? gActiveJokerTarget.secUid : DAIRealCurrentSecUID();
    if (useUID.length > 0) {
        DAIJokerSafeSetKVC(dc, @"userID", useUID);
        DAIJokerSafeSetKVC(dc, @"userId", useUID);
    }
    if (useSecUID.length > 0) {
        DAIJokerSafeSetKVC(dc, @"secUserID", useSecUID);
        DAIJokerSafeSetKVC(dc, @"secUserId", useSecUID);
    }
    // IMPORTANT: Keep isCurrentUser = NO on PostWorkDataController ONLY while Joker is active so pagination queries target's public posts instead of realMe's!
    DAIJokerSafeSetKVC(dc, @"isCurrentUser", @(!jokerActive));
}

static long long DAIJokerEstimatedPlayCountForModel(id model);

/// Remove any works belonging to realMe from "我"'s disguised works dataSource AND patch 0 playCount so "我" grid shows realistic ▷ counts!
static void DAIFilterOwnWorksOutOfDisguisedDC(id dc) {
    if (!dc || ![DAIJokerProfile isCurrentlyActive] || !gActiveJokerTarget) return;
    NSString *realUID = DAIRealCurrentUID();
    BOOL shouldFilterOwn = (realUID.length > 0 && ![realUID isEqualToString:gActiveJokerTarget.uid]);

    id ds = DAIJokerKVC(dc, @"dataSource");
    if (![ds isKindOfClass:[NSMutableArray class]]) return;
    NSMutableArray *arr = (NSMutableArray *)ds;
    if (arr.count == 0) return;

    NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < arr.count; i++) {
        id item = arr[i];
        if (shouldFilterOwn) {
            id author = DAIJokerKVC(item, @"author");
            NSString *aUID = DAIJokerStr(DAIJokerKVC(author, @"userID"));
            if (aUID.length > 0 && [aUID isEqualToString:realUID]) {
                [toRemove addIndex:i];
                continue;
            }
        }
        // Patch 0 playCount on disguised target's works so "我" works grid doesn't display "▷ 0"
        id stats = DAIJokerKVC(item, @"statistics");
        if (stats) {
            long long pc = [DAIJokerKVC(stats, @"playCount") longLongValue];
            if (pc <= 0) {
                long long est = DAIJokerEstimatedPlayCountForModel(item);
                DAIJokerSafeSetKVC(stats, @"playCount", @(est));
            }
        }
    }
    if (toRemove.count > 0) {
        [arr removeObjectsAtIndexes:toRemove];
    }
}

static void DAIReloadCollectionViewsInView(UIView *view, NSInteger depth) {
    if (!view || depth > 6) return;
    if ([view isKindOfClass:[UICollectionView class]]) {
        [(UICollectionView *)view reloadData];
    } else if ([view isKindOfClass:[UITableView class]]) {
        [(UITableView *)view reloadData];
    }
    for (UIView *sub in view.subviews) {
        DAIReloadCollectionViewsInView(sub, depth + 1);
    }
}

/// Dynamically hook pagination & params methods on "我"'s PostWorkDataController class (ONLY acts on instances tagged kDAIAssocIsMyHomeWorkDCKey!)
static void DAIHookMyWorkDCClassIfNeeded(id dc) {
    if (!dc) return;
    objc_setAssociatedObject(dc, &kDAIAssocIsMyHomeWorkDCKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!gHookedWorkDCClasses) gHookedWorkDCClasses = [NSMutableSet set];
    Class cls = [dc class];
    NSString *clsName = NSStringFromClass(cls);
    if (!clsName || [gHookedWorkDCClasses containsObject:clsName]) return;
    [gHookedWorkDCClasses addObject:clsName];

    // 1. Hook 1-arg loadMore / refresh / initFetch (void (^)(NSError *))
    NSArray<NSString *> *oneArgSels = @[
        @"loadMoreWithCompletion:",
        @"refreshWithCompletion:",
        @"initFetchWithCompletion:"
    ];
    for (NSString *selName in oneArgSels) {
        SEL sel = NSSelectorFromString(selName);
        Class owner = cls;
        Method m = NULL;
        while (owner && [NSStringFromClass(owner) hasPrefix:@"AWE"]) {
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(owner, &mc);
            BOOL found = NO;
            for (unsigned int i = 0; i < mc; i++) {
                if (method_getName(ml[i]) == sel) { found = YES; m = ml[i]; break; }
            }
            if (ml) free(ml);
            if (found) break;
            owner = class_getSuperclass(owner);
        }
        if (!m || !owner) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(owner), selName];
        if ([gHookedWorkDCClasses containsObject:key]) continue;

        __block IMP capturedOrig = method_getImplementation(m);
        IMP repl = imp_implementationWithBlock(^(id selfObj, id completion) {
            BOOL isMyDC = [objc_getAssociatedObject(selfObj, &kDAIAssocIsMyHomeWorkDCKey) boolValue];
            BOOL active = (isMyDC && [DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget != nil);
            if (active) {
                DAIStampTargetIdentityOnWorkDC(selfObj, YES);
            }
            id wrappedComp = completion;
            if (active && completion) {
                void (^origBlock)(id) = [completion copy];
                wrappedComp = ^(id errOrResp) {
                    DAIStampTargetIdentityOnWorkDC(selfObj, YES);
                    DAIFilterOwnWorksOutOfDisguisedDC(selfObj);
                    if (origBlock) origBlock(errOrResp);
                };
            }
            if (capturedOrig) {
                ((void (*)(id, SEL, id))capturedOrig)(selfObj, sel, wrappedComp);
            }
        });
        IMP actual = DAISafeSwizzle(owner, sel, NO, 'v', "@", repl);
        if (actual) {
            capturedOrig = actual;
            [gHookedWorkDCClasses addObject:key];
        } else {
            imp_removeBlock(repl);
        }
    }

    // 1b. Hook 2-arg completion loadMoreWithFilteredCompletion: (void (^)(NSArray *, NSError *))
    {
        SEL sel = NSSelectorFromString(@"loadMoreWithFilteredCompletion:");
        Class owner = cls;
        Method m = NULL;
        while (owner && [NSStringFromClass(owner) hasPrefix:@"AWE"]) {
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(owner, &mc);
            BOOL found = NO;
            for (unsigned int i = 0; i < mc; i++) {
                if (method_getName(ml[i]) == sel) { found = YES; m = ml[i]; break; }
            }
            if (ml) free(ml);
            if (found) break;
            owner = class_getSuperclass(owner);
        }
        if (m && owner) {
            NSString *key = [NSString stringWithFormat:@"%@|loadMoreWithFilteredCompletion:", NSStringFromClass(owner)];
            if (![gHookedWorkDCClasses containsObject:key]) {
                __block IMP capturedOrig = method_getImplementation(m);
                IMP repl = imp_implementationWithBlock(^(id selfObj, id completion) {
                    BOOL isMyDC = [objc_getAssociatedObject(selfObj, &kDAIAssocIsMyHomeWorkDCKey) boolValue];
                    BOOL active = (isMyDC && [DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget != nil);
                    if (active) {
                        DAIStampTargetIdentityOnWorkDC(selfObj, YES);
                    }
                    id wrappedComp = completion;
                    if (active && completion) {
                        void (^origBlock)(id, id) = [completion copy];
                        wrappedComp = ^(id listArg, id errArg) {
                            DAIStampTargetIdentityOnWorkDC(selfObj, YES);
                            DAIFilterOwnWorksOutOfDisguisedDC(selfObj);
                            if (origBlock) origBlock(listArg, errArg);
                        };
                    }
                    if (capturedOrig) {
                        ((void (*)(id, SEL, id))capturedOrig)(selfObj, sel, wrappedComp);
                    }
                });
                IMP actual = DAISafeSwizzle(owner, sel, NO, 'v', "@", repl);
                if (actual) {
                    capturedOrig = actual;
                    [gHookedWorkDCClasses addObject:key];
                } else {
                    imp_removeBlock(repl);
                }
            }
        }
    }

    // 1c. Hook userID / secUserID / isCurrentUser getters on tagged "我" PostWorkDataController so ANY internal request builder uses target!
    for (NSString *gSelName in @[@"userID", @"userId", @"secUserID", @"secUserId"]) {
        SEL gSel = NSSelectorFromString(gSelName);
        Class gOwner = cls;
        Method gm = NULL;
        while (gOwner && [NSStringFromClass(gOwner) hasPrefix:@"AWE"]) {
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(gOwner, &mc);
            BOOL found = NO;
            for (unsigned int i = 0; i < mc; i++) {
                if (method_getName(ml[i]) == gSel) { found = YES; gm = ml[i]; break; }
            }
            if (ml) free(ml);
            if (found) break;
            gOwner = class_getSuperclass(gOwner);
        }
        if (!gm || !gOwner) continue;
        NSString *gkey = [NSString stringWithFormat:@"%@|get_%@", NSStringFromClass(gOwner), gSelName];
        if ([gHookedWorkDCClasses containsObject:gkey]) continue;
        BOOL isSec = [gSelName.lowercaseString containsString:@"sec"];
        __block IMP capturedOrig = method_getImplementation(gm);
        IMP repl = imp_implementationWithBlock(^id(id selfObj) {
            BOOL isMyDC = [objc_getAssociatedObject(selfObj, &kDAIAssocIsMyHomeWorkDCKey) boolValue];
            if (isMyDC && [DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget) {
                NSString *v = isSec ? gActiveJokerTarget.secUid : gActiveJokerTarget.uid;
                if (v.length > 0) return v;
            }
            return capturedOrig ? ((id (*)(id, SEL))capturedOrig)(selfObj, gSel) : nil;
        });
        IMP actual = DAISafeSwizzle(gOwner, gSel, NO, '@', "", repl);
        if (actual) {
            capturedOrig = actual;
            [gHookedWorkDCClasses addObject:gkey];
        } else {
            imp_removeBlock(repl);
        }
    }

    // 2. Hook 3-arg fetchWithCount:type:completion: if present
    SEL fetchSel = NSSelectorFromString(@"fetchWithCount:type:completion:");
    Class fOwner = cls;
    Method fm = NULL;
    while (fOwner && [NSStringFromClass(fOwner) hasPrefix:@"AWE"]) {
        unsigned int mc = 0;
        Method *ml = class_copyMethodList(fOwner, &mc);
        BOOL found = NO;
        for (unsigned int i = 0; i < mc; i++) {
            if (method_getName(ml[i]) == fetchSel) { found = YES; fm = ml[i]; break; }
        }
        if (ml) free(ml);
        if (found) break;
        fOwner = class_getSuperclass(fOwner);
    }
    if (fm && fOwner) {
        NSString *fkey = [NSString stringWithFormat:@"%@|fetchWithCount:type:completion:", NSStringFromClass(fOwner)];
        if (![gHookedWorkDCClasses containsObject:fkey]) {
            __block IMP capturedOrig = method_getImplementation(fm);
            IMP repl = imp_implementationWithBlock(^(id selfObj, NSInteger count, NSInteger type, id completion) {
                BOOL isMyDC = [objc_getAssociatedObject(selfObj, &kDAIAssocIsMyHomeWorkDCKey) boolValue];
                BOOL active = (isMyDC && [DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget != nil);
                if (active) {
                    DAIStampTargetIdentityOnWorkDC(selfObj, YES);
                }
                id wrappedComp = completion;
                if (active && completion) {
                    void (^origBlock)(id) = [completion copy];
                    wrappedComp = ^(id errOrResp) {
                        DAIStampTargetIdentityOnWorkDC(selfObj, YES);
                        DAIFilterOwnWorksOutOfDisguisedDC(selfObj);
                        if (origBlock) origBlock(errOrResp);
                    };
                }
                if (capturedOrig) {
                    ((void (*)(id, SEL, NSInteger, NSInteger, id))capturedOrig)(selfObj, fetchSel, count, type, wrappedComp);
                }
            });
            IMP actual = DAISafeSwizzle(fOwner, fetchSel, NO, 'v', "qq@", repl);
            if (actual) {
                capturedOrig = actual;
                [gHookedWorkDCClasses addObject:fkey];
            } else {
                imp_removeBlock(repl);
            }
        }
    }

    // 3. Hook params dictionary builders (getParams / requestParams / commonParams) so /aweme/v1/aweme/post/ ALWAYS carries target uid/sec_user_id!
    for (NSString *pSelName in @[@"getParams", @"requestParams", @"commonParams"]) {
        SEL pSel = NSSelectorFromString(pSelName);
        Class pOwner = cls;
        Method pm = NULL;
        while (pOwner && [NSStringFromClass(pOwner) hasPrefix:@"AWE"]) {
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(pOwner, &mc);
            BOOL found = NO;
            for (unsigned int i = 0; i < mc; i++) {
                if (method_getName(ml[i]) == pSel) { found = YES; pm = ml[i]; break; }
            }
            if (ml) free(ml);
            if (found) break;
            pOwner = class_getSuperclass(pOwner);
        }
        if (!pm || !pOwner) continue;
        NSString *pkey = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(pOwner), pSelName];
        if ([gHookedWorkDCClasses containsObject:pkey]) continue;

        __block IMP capturedOrig = method_getImplementation(pm);
        IMP repl = imp_implementationWithBlock(^id(id selfObj) {
            id res = capturedOrig ? ((id (*)(id, SEL))capturedOrig)(selfObj, pSel) : nil;
            BOOL isMyDC = [objc_getAssociatedObject(selfObj, &kDAIAssocIsMyHomeWorkDCKey) boolValue];
            if (isMyDC && [DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget && [res isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *mut = [(NSDictionary *)res mutableCopy];
                if (gActiveJokerTarget.uid.length > 0 && mut[@"user_id"]) {
                    mut[@"user_id"] = gActiveJokerTarget.uid;
                }
                if (gActiveJokerTarget.secUid.length > 0) {
                    mut[@"sec_user_id"] = gActiveJokerTarget.secUid;
                }
                return mut;
            }
            return res;
        });
        IMP actual = DAISafeSwizzle(pOwner, pSel, NO, '@', "", repl);
        if (actual) {
            capturedOrig = actual;
            [gHookedWorkDCClasses addObject:pkey];
        } else {
            imp_removeBlock(repl);
        }
    }
}

static void DAISyncHomeStickyNavTitle(UIViewController *homeVC) {
    if (!homeVC || !homeVC.viewIfLoaded) return;
    id realMe = DAIRealCurrentLoginUser();
    NSString *realNick = DAIJokerStr(DAIJokerKVC(realMe, @"nickname"));
    if (realNick.length == 0) return;
    BOOL active = ([DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget.nickname.length > 0);
    UIView *root = homeVC.viewIfLoaded;
    CGFloat maxNavY = root.safeAreaInsets.top + 88.0;

    void (^walk)(UIView *, NSInteger) = nil;
    __block void (^weakWalk)(UIView *, NSInteger) = nil;
    walk = ^(UIView *v, NSInteger depth) {
        if (!v || depth > 6) return;
        if ([v isKindOfClass:[UILabel class]]) {
            UILabel *lbl = (UILabel *)v;
            CGRect r = [lbl convertRect:lbl.bounds toView:root];
            if (CGRectGetMinY(r) >= -10.0 && CGRectGetMaxY(r) <= maxNavY) {
                if (active && [lbl.text isEqualToString:realNick]) {
                    lbl.text = gActiveJokerTarget.nickname;
                    objc_setAssociatedObject(lbl, &kDAIAssocNavTitlePatchedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else if (!active && [objc_getAssociatedObject(lbl, &kDAIAssocNavTitlePatchedKey) boolValue]) {
                    lbl.text = realNick;
                    objc_setAssociatedObject(lbl, &kDAIAssocNavTitlePatchedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
        }
        for (UIView *sub in v.subviews) {
            if (weakWalk) weakWalk(sub, depth + 1);
        }
    };
    weakWalk = walk;
    walk(root, 0);
    weakWalk = nil;
}

static BOOL DAIIsHomeVCTopVisibleNow(void);

/// Rewrite /aweme/v1/aweme/post/ params ONLY when Joker is active AND the request is asking for realMe's own posts!
/// NEVER touches feed, comments, IM, search, or other users' profiles!
static NSDictionary * _Nullable DAIRewriteMyPostWorkParamsIfNeeded(NSString *urlString, NSDictionary * _Nullable params) {
    if (![DAIJokerProfile isCurrentlyActive] || !gActiveJokerTarget) return params;
    if (![urlString isKindOfClass:[NSString class]] || ![urlString containsString:@"/aweme/v1/aweme/post"]) {
        return params;
    }
    if (gActiveJokerTarget.secUid.length == 0 && gActiveJokerTarget.uid.length == 0) return params;

    NSString *realUID = DAIRealCurrentUID();
    NSString *realSecUID = DAIRealCurrentSecUID();
    NSDictionary *p = [params isKindOfClass:[NSDictionary class]] ? params : @{};
    NSString *reqSec = DAIJokerStr(p[@"sec_user_id"]);
    NSString *reqUID = DAIJokerStr(p[@"user_id"]);

    // If explicitly requesting some OTHER user (not realMe), leave 100% untouched!
    if (reqSec.length > 0 && realSecUID.length > 0 && ![reqSec isEqualToString:realSecUID]) {
        return params;
    }
    if (reqUID.length > 0 && ![reqUID isEqualToString:@"0"] && realUID.length > 0 && ![reqUID isEqualToString:realUID]) {
        return params;
    }

    // Confirm this request actually targets realMe (matching realSecUID / realUID, or session-inferred while on "我")
    BOOL targetsMe = (reqSec.length > 0 && realSecUID.length > 0 && [reqSec isEqualToString:realSecUID]) ||
                     (reqUID.length > 0 && realUID.length > 0 && [reqUID isEqualToString:realUID]) ||
                     (reqSec.length == 0 && (reqUID.length == 0 || [reqUID isEqualToString:@"0"]) && (DAIIsHomeVCTopVisibleNow() || gProgrammaticRefresh));
    if (!targetsMe) return params;

    NSMutableDictionary *mut = [p mutableCopy];
    if (gActiveJokerTarget.secUid.length > 0) {
        mut[@"sec_user_id"] = gActiveJokerTarget.secUid;
    }
    if (gActiveJokerTarget.uid.length > 0) {
        mut[@"user_id"] = gActiveJokerTarget.uid;
    }
    if (mut[@"source"]) {
        mut[@"source"] = @"0";
    }
    // Ensure a full page (at least 18 works) loads cleanly instead of tiny initial cache batch
    long long reqCnt = [mut[@"count"] longLongValue];
    if (reqCnt > 0 && reqCnt < 18) {
        mut[@"count"] = @(20);
    }
    return mut;
}

static void DAIPatchPostWorkResponsePlayCounts(id resp) {
    if (!resp || ![DAIJokerProfile isCurrentlyActive]) return;
    NSArray *list = nil;
    if ([resp isKindOfClass:[NSDictionary class]]) {
        id rawList = ((NSDictionary *)resp)[@"aweme_list"];
        if ([rawList isKindOfClass:[NSArray class]]) list = rawList;
    } else {
        id rawList = DAIJokerKVC(resp, @"awemeList") ?: DAIJokerKVC(resp, @"list") ?: DAIJokerKVC(resp, @"dataList");
        if ([rawList isKindOfClass:[NSArray class]]) list = rawList;
    }
    for (id item in list) {
        if ([item isKindOfClass:[NSDictionary class]]) continue;
        id stats = DAIJokerKVC(item, @"statistics");
        if (stats) {
            long long pc = [DAIJokerKVC(stats, @"playCount") longLongValue];
            if (pc <= 0) {
                long long est = DAIJokerEstimatedPlayCountForModel(item);
                DAIJokerSafeSetKVC(stats, @"playCount", @(est));
            }
        }
    }
}

static void DAIInstallPostWorkNetworkAndStatsHooks(void) {
    Class netCls = NSClassFromString(@"AWENetworkService");
    if (netCls) {
        // 1. +[AWENetworkService getWithURLString:params:modelClass:completion:]
        {
            SEL sel = NSSelectorFromString(@"getWithURLString:params:modelClass:completion:");
            Method m = class_getClassMethod(netCls, sel);
            if (m) {
                __block IMP capturedOrig = method_getImplementation(m);
                IMP replObj = imp_implementationWithBlock(^id(id selfObj, NSString *url, NSDictionary *params, Class modelCls, id completion) {
                    NSDictionary *effParams = DAIRewriteMyPostWorkParamsIfNeeded(url, params);
                    id effComp = completion;
                    if (effParams != params && completion) {
                        void (^origCb)(id, id) = [completion copy];
                        effComp = ^(id resp, id err) {
                            DAIPatchPostWorkResponsePlayCounts(resp);
                            if (origCb) origCb(resp, err);
                        };
                    }
                    return capturedOrig ? ((id (*)(id, SEL, id, id, Class, id))capturedOrig)(selfObj, sel, url, effParams, modelCls, effComp) : nil;
                });
                IMP actual = DAISafeSwizzle(netCls, sel, YES, '@', "@@@@", replObj);
                if (actual) {
                    capturedOrig = actual;
                } else {
                    imp_removeBlock(replObj);
                    IMP replVoid = imp_implementationWithBlock(^(id selfObj, NSString *url, NSDictionary *params, Class modelCls, id completion) {
                        NSDictionary *effParams = DAIRewriteMyPostWorkParamsIfNeeded(url, params);
                        id effComp = completion;
                        if (effParams != params && completion) {
                            void (^origCb)(id, id) = [completion copy];
                            effComp = ^(id resp, id err) {
                                DAIPatchPostWorkResponsePlayCounts(resp);
                                if (origCb) origCb(resp, err);
                            };
                        }
                        if (capturedOrig) ((void (*)(id, SEL, id, id, Class, id))capturedOrig)(selfObj, sel, url, effParams, modelCls, effComp);
                    });
                    IMP actualV = DAISafeSwizzle(netCls, sel, YES, 'v', "@@@@", replVoid);
                    if (actualV) capturedOrig = actualV; else imp_removeBlock(replVoid);
                }
            }
        }

        // 2. +[AWENetworkService getWithURLString:params:completion:]
        {
            SEL sel = NSSelectorFromString(@"getWithURLString:params:completion:");
            Method m = class_getClassMethod(netCls, sel);
            if (m) {
                __block IMP capturedOrig = method_getImplementation(m);
                IMP replObj = imp_implementationWithBlock(^id(id selfObj, NSString *url, NSDictionary *params, id completion) {
                    NSDictionary *effParams = DAIRewriteMyPostWorkParamsIfNeeded(url, params);
                    id effComp = completion;
                    if (effParams != params && completion) {
                        void (^origCb)(id, id) = [completion copy];
                        effComp = ^(id resp, id err) {
                            DAIPatchPostWorkResponsePlayCounts(resp);
                            if (origCb) origCb(resp, err);
                        };
                    }
                    return capturedOrig ? ((id (*)(id, SEL, id, id, id))capturedOrig)(selfObj, sel, url, effParams, effComp) : nil;
                });
                IMP actual = DAISafeSwizzle(netCls, sel, YES, '@', "@@@", replObj);
                if (actual) {
                    capturedOrig = actual;
                } else {
                    imp_removeBlock(replObj);
                    IMP replVoid = imp_implementationWithBlock(^(id selfObj, NSString *url, NSDictionary *params, id completion) {
                        NSDictionary *effParams = DAIRewriteMyPostWorkParamsIfNeeded(url, params);
                        id effComp = completion;
                        if (effParams != params && completion) {
                            void (^origCb)(id, id) = [completion copy];
                            effComp = ^(id resp, id err) {
                                DAIPatchPostWorkResponsePlayCounts(resp);
                                if (origCb) origCb(resp, err);
                            };
                        }
                        if (capturedOrig) ((void (*)(id, SEL, id, id, id))capturedOrig)(selfObj, sel, url, effParams, effComp);
                    });
                    IMP actualV = DAISafeSwizzle(netCls, sel, YES, 'v', "@@@", replVoid);
                    if (actualV) capturedOrig = actualV; else imp_removeBlock(replVoid);
                }
            }
        }

        // 3. +[AWENetworkService getWithURLString:params:needCommonParams:modelClass:completion:]
        {
            SEL sel = NSSelectorFromString(@"getWithURLString:params:needCommonParams:modelClass:completion:");
            Method m = class_getClassMethod(netCls, sel);
            if (m) {
                __block IMP capturedOrig = method_getImplementation(m);
                IMP replObj = imp_implementationWithBlock(^id(id selfObj, NSString *url, NSDictionary *params, BOOL needCommon, Class modelCls, id completion) {
                    NSDictionary *effParams = DAIRewriteMyPostWorkParamsIfNeeded(url, params);
                    id effComp = completion;
                    if (effParams != params && completion) {
                        void (^origCb)(id, id) = [completion copy];
                        effComp = ^(id resp, id err) {
                            DAIPatchPostWorkResponsePlayCounts(resp);
                            if (origCb) origCb(resp, err);
                        };
                    }
                    return capturedOrig ? ((id (*)(id, SEL, id, id, BOOL, Class, id))capturedOrig)(selfObj, sel, url, effParams, needCommon, modelCls, effComp) : nil;
                });
                IMP actual = DAISafeSwizzle(netCls, sel, YES, '@', "@@B@@", replObj);
                if (actual) {
                    capturedOrig = actual;
                } else {
                    imp_removeBlock(replObj);
                }
            }
        }

        // 3b. +[AWENetworkService getWithURLString:params:modelClass:responseBlock:completionBlock:]
        {
            SEL sel = NSSelectorFromString(@"getWithURLString:params:modelClass:responseBlock:completionBlock:");
            Method m = class_getClassMethod(netCls, sel);
            if (m) {
                __block IMP capturedOrig = method_getImplementation(m);
                IMP replObj = imp_implementationWithBlock(^id(id selfObj, NSString *url, NSDictionary *params, Class modelCls, id respBlock, id completion) {
                    NSDictionary *effParams = DAIRewriteMyPostWorkParamsIfNeeded(url, params);
                    return capturedOrig ? ((id (*)(id, SEL, id, id, Class, id, id))capturedOrig)(selfObj, sel, url, effParams, modelCls, respBlock, completion) : nil;
                });
                IMP actual = DAISafeSwizzle(netCls, sel, YES, '@', "@@@@@", replObj);
                if (actual) {
                    capturedOrig = actual;
                } else {
                    imp_removeBlock(replObj);
                }
            }
        }

        // 4. +[AWENetworkService requestWithRequest:] (catches AWENetworkRequest-based PostWork pagination directly!)
        {
            SEL sel = NSSelectorFromString(@"requestWithRequest:");
            Method m = class_getClassMethod(netCls, sel);
            if (m) {
                __block IMP capturedOrig = method_getImplementation(m);
                IMP replObj = imp_implementationWithBlock(^id(id selfObj, id reqObj) {
                    if (reqObj && [DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget) {
                        NSString *u = DAIJokerStr(DAIJokerKVC(reqObj, @"urlString") ?: DAIJokerKVC(reqObj, @"URLString"));
                        if ([u containsString:@"/aweme/v1/aweme/post"]) {
                            NSDictionary *origP = DAIJokerKVC(reqObj, @"params");
                            NSDictionary *effP = DAIRewriteMyPostWorkParamsIfNeeded(u, origP);
                            if (effP && effP != origP) {
                                DAIJokerSafeSetKVC(reqObj, @"params", effP);
                            }
                            NSString *realSec = DAIRealCurrentSecUID();
                            NSString *realUID = DAIRealCurrentUID();
                            NSString *patchedU = u;
                            if (realSec.length > 0 && gActiveJokerTarget.secUid.length > 0 && [patchedU containsString:realSec]) {
                                patchedU = [patchedU stringByReplacingOccurrencesOfString:realSec withString:gActiveJokerTarget.secUid];
                            }
                            if (realUID.length > 0 && gActiveJokerTarget.uid.length > 0 && [patchedU containsString:realUID]) {
                                patchedU = [patchedU stringByReplacingOccurrencesOfString:realUID withString:gActiveJokerTarget.uid];
                            }
                            if (![patchedU isEqualToString:u]) {
                                DAIJokerSafeSetKVC(reqObj, @"urlString", patchedU);
                                DAIJokerSafeSetKVC(reqObj, @"URLString", patchedU);
                            }
                        }
                    }
                    return capturedOrig ? ((id (*)(id, SEL, id))capturedOrig)(selfObj, sel, reqObj) : nil;
                });
                IMP actual = DAISafeSwizzle(netCls, sel, YES, '@', "@", replObj);
                if (actual) {
                    capturedOrig = actual;
                } else {
                    imp_removeBlock(replObj);
                }
            }
        }
    }

    // 5. AWEAwemeStatisticsModel -playCount: fill realistic non-zero playCount ONLY when viewing disguised "我"!
    Class statsCls = NSClassFromString(@"AWEAwemeStatisticsModel");
    if (statsCls) {
        SEL pcSel = NSSelectorFromString(@"playCount");
        Method m = class_getInstanceMethod(statsCls, pcSel);
        if (m) {
            __block IMP capturedOrig = method_getImplementation(m);
            IMP replObj = imp_implementationWithBlock(^id(id selfObj) {
                id raw = capturedOrig ? ((id (*)(id, SEL))capturedOrig)(selfObj, pcSel) : nil;
                if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow()) {
                    long long v = [raw respondsToSelector:@selector(longLongValue)] ? [raw longLongValue] : 0;
                    if (v <= 0) {
                        long long digg = [DAIJokerKVC(selfObj, @"diggCount") longLongValue];
                        NSUInteger jitter = (((uintptr_t)(__bridge void *)selfObj >> 4) % 850) + 140;
                        long long est = (digg > 0) ? (digg * 16 + (long long)jitter) : (1200 + (long long)jitter);
                        return @(est);
                    }
                }
                return raw;
            });
            IMP actualObj = DAISafeSwizzle(statsCls, pcSel, NO, '@', "", replObj);
            if (actualObj) {
                capturedOrig = actualObj;
            } else {
                imp_removeBlock(replObj);
                IMP replInt = imp_implementationWithBlock(^long long(id selfObj) {
                    long long raw = capturedOrig ? ((long long (*)(id, SEL))capturedOrig)(selfObj, pcSel) : 0;
                    if (raw <= 0 && [DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow()) {
                        long long digg = [DAIJokerKVC(selfObj, @"diggCount") longLongValue];
                        NSUInteger jitter = (((uintptr_t)(__bridge void *)selfObj >> 4) % 850) + 140;
                        return (digg > 0) ? (digg * 16 + (long long)jitter) : (1200 + (long long)jitter);
                    }
                    return raw;
                });
                IMP actualInt = DAISafeSwizzle(statsCls, pcSel, NO, 'q', "", replInt);
                if (actualInt) capturedOrig = actualInt; else imp_removeBlock(replInt);
            }
        }
    }
}

static void DAISyncWorkDataController(id dc, BOOL jokerActive, BOOL forceResetList, UIViewController * _Nullable ownerVC) {
    if (!dc) return;
    NSString *cn = NSStringFromClass([dc class]);
    BOOL isWorkDC = ([cn containsString:@"PostWork"] || [cn containsString:@"UserWork"] || [cn containsString:@"AwemePost"] || [cn containsString:@"WorkDataController"]);
    if (!isWorkDC) return;

    DAIHookMyWorkDCClassIfNeeded(dc);
    DAIStampTargetIdentityOnWorkDC(dc, jokerActive);

    if (!forceResetList) {
        if (jokerActive) DAIFilterOwnWorksOutOfDisguisedDC(dc);
        return;
    }

    DAIJokerSafeSetKVC(dc, @"useCache", @NO);
    DAIJokerSafeSetKVC(dc, @"maxCursor", @(0));
    DAIJokerSafeSetKVC(dc, @"minCursor", @(0));
    DAIJokerSafeSetKVC(dc, @"cursor", @(0));
    DAIJokerSafeSetKVC(dc, @"loadmoreHasMore", @YES);
    DAIJokerSafeSetKVC(dc, @"hasMore", @YES);

    id ds = DAIJokerKVC(dc, @"dataSource");
    if ([ds isKindOfClass:[NSMutableArray class]]) {
        [(NSMutableArray *)ds removeAllObjects];
    }

    __weak UIViewController *weakOwner = ownerVC;
    void (^onDone)(NSError *) = ^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([DAIJokerProfile isCurrentlyActive]) {
                DAIFilterOwnWorksOutOfDisguisedDC(dc);
            }
            UIViewController *ov = weakOwner;
            if (ov) {
                SEL rSel = NSSelectorFromString(@"reloadData");
                if ([ov respondsToSelector:rSel]) {
                    @try { ((void (*)(id, SEL))objc_msgSend)(ov, rSel); } @catch (NSException *e) {}
                }
                if (ov.viewIfLoaded) {
                    DAIReloadCollectionViewsInView(ov.viewIfLoaded, 0);
                }
            }
        });
    };

    SEL refreshComp = NSSelectorFromString(@"refreshWithCompletion:");
    SEL initFetch = NSSelectorFromString(@"initFetchWithCompletion:");
    if ([dc respondsToSelector:refreshComp]) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(dc, refreshComp, onDone); } @catch (NSException *e) {}
    } else if ([dc respondsToSelector:initFetch]) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(dc, initFetch, onDone); } @catch (NSException *e) {}
    }
}

static void DAITriggerNativeRefreshOnVC(UIViewController *vc, NSInteger depth, BOOL forceResetWorks) {
    if (!vc || depth > 7) return;
    if (DAIIsOtherProfileVC(vc)) return; // NEVER touch other users' profile VCs!
    BOOL jokerActive = ([DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget != nil);
    NSString *cn = NSStringFromClass([vc class]);

    // Sync child PostWork VC & its dataController so native works grid loads target's real works!
    if ([cn containsString:@"PostWork"] || [cn containsString:@"UserWork"] || [cn containsString:@"WorkViewController"]) {
        NSString *useUID = (jokerActive && gActiveJokerTarget.uid.length > 0) ? gActiveJokerTarget.uid : DAIRealCurrentUID();
        NSString *useSecUID = (jokerActive && gActiveJokerTarget.secUid.length > 0) ? gActiveJokerTarget.secUid : DAIRealCurrentSecUID();
        if (useUID.length > 0) DAIJokerSafeSetKVC(vc, @"userID", useUID);
        if (useSecUID.length > 0) DAIJokerSafeSetKVC(vc, @"secUserID", useSecUID);
        if (jokerActive && gActiveJokerTarget.rawTargetUserModel) {
            DAIJokerSafeSetKVC(vc, @"user", gActiveJokerTarget.rawTargetUserModel);
            DAIJokerSafeSetKVC(vc, @"userModel", gActiveJokerTarget.rawTargetUserModel);
        } else if (!jokerActive) {
            id realMe = DAIRealCurrentLoginUser();
            if (realMe) {
                DAIJokerSafeSetKVC(vc, @"user", realMe);
                DAIJokerSafeSetKVC(vc, @"userModel", realMe);
            }
        }
        id dc = DAIJokerKVC(vc, @"dataController") ?: DAIJokerKVC(vc, @"postWorkDataController");
        DAISyncWorkDataController(dc, jokerActive, forceResetWorks, vc);
    } else {
        id dc = DAIJokerKVC(vc, @"dataController");
        if (dc) DAISyncWorkDataController(dc, jokerActive, forceResetWorks, vc);
    }

    SEL cfgSel = NSSelectorFromString(@"configWithContext:user:useCache:");
    if ([vc respondsToSelector:cfgSel]) {
        id userToShow = (jokerActive && gActiveJokerTarget.displayUserModel)
            ? gActiveJokerTarget.displayUserModel
            : DAIRealCurrentLoginUser();
        id ctx = DAIJokerKVC(vc, @"context") ?: DAIJokerKVC(vc, @"pageContext");
        if (userToShow) {
            @try {
                ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(vc, cfgSel, ctx, userToShow, NO);
            } @catch (NSException *e) {}
        }
    }

    if (forceResetWorks) {
        NSArray<NSString *> *sels = @[@"refreshUserData", @"refreshData", @"reloadData", @"p_refreshData", @"refreshDataIfNeed"];
        for (NSString *s in sels) {
            SEL sel = NSSelectorFromString(s);
            if ([vc respondsToSelector:sel]) {
                @try { ((void (*)(id, SEL))objc_msgSend)(vc, sel); } @catch (NSException *e) {}
                break;
            }
        }
    }

    NSMutableArray<UIViewController *> *children = [NSMutableArray arrayWithArray:vc.childViewControllers];
    for (NSString *tabKey in @[@"tabContainerVC", @"mergedTabContainerVC", @"currentTabVC", @"postWorkVC", @"headerVC"]) {
        id obj = DAIJokerKVC(vc, tabKey);
        if ([obj isKindOfClass:[UIViewController class]] && ![children containsObject:obj]) {
            [children addObject:obj];
        }
    }
    for (UIViewController *child in children) {
        DAITriggerNativeRefreshOnVC(child, depth + 1, forceResetWorks);
    }
}

static void DAIRefreshNativeHomeProfileWithForceReset(BOOL forceResetWorks) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *homeVC = gLastHomeVC;
        if (!homeVC || !DAIIsStrictlyMyHomeVC(homeVC)) {
            UIWindow *win = [DAIVideoExtractor activeKeyWindow];
            homeVC = DAIFindHomeVCInHierarchy(win.rootViewController);
            gLastHomeVC = homeVC;
        }
        if (!homeVC) return;

        gProgrammaticRefresh = YES;
        if ([DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget) {
            gAppliedTargetUIDOnHomeVC = gActiveJokerTarget.uid.length > 0 ? gActiveJokerTarget.uid : gActiveJokerTarget.nickname;
        } else {
            gAppliedTargetUIDOnHomeVC = nil;
        }
        DAITriggerNativeRefreshOnVC(homeVC, 0, forceResetWorks);
        DAISyncHomeStickyNavTitle(homeVC);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            gProgrammaticRefresh = NO;
            if (homeVC) DAISyncHomeStickyNavTitle(homeVC);
        });
    });
}

static void DAIRefreshNativeHomeProfile(void) {
    DAIRefreshNativeHomeProfileWithForceReset(YES);
}

#pragma mark - Quick Joker Button on Profile Cover / Background Image

@interface DAIJokerQuickButtonTarget : NSObject
+ (instancetype)shared;
- (void)quickJokerTapped;
@end

@implementation DAIJokerQuickButtonTarget
+ (instancetype)shared {
    static DAIJokerQuickButtonTarget *t = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ t = [[DAIJokerQuickButtonTarget alloc] init]; });
    return t;
}
- (void)quickJokerTapped {
    [DAIJokerProfile triggerFromCurrentScreenAuthor];
}
@end

static UIView *DAIFindCoverBannerHostView(UIView *root, NSInteger depth) {
    if (!root || depth > 6) return nil;
    NSString *cn = NSStringFromClass([root class]);
    if ([cn containsString:@"Cover"] || [cn containsString:@"BackgroundImage"] || [cn containsString:@"HeaderView"]) {
        if (root.bounds.size.width >= 200 && root.bounds.size.height >= 100 && root.bounds.size.height <= 360) {
            return root;
        }
    }
    for (UIView *sub in root.subviews) {
        UIView *hit = DAIFindCoverBannerHostView(sub, depth + 1);
        if (hit) return hit;
    }
    return nil;
}

static void DAIShowQuickJokerButtonOnProfileVC(UIViewController * _Nullable profileVC) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!profileVC || !profileVC.viewIfLoaded || ![DAIConfig shared].jokerEnabled || ![DAIConfig shared].hasAcceptedJokerDisclaimer) {
            [gQuickJokerButton removeFromSuperview];
            gQuickJokerButton.hidden = YES;
            return;
        }
        if (!gQuickJokerButton) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.46];
            [btn setTitle:@"✦ 伪装" forState:UIControlStateNormal];
            [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            btn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
            btn.layer.cornerRadius = 15.0;
            btn.layer.borderWidth = 0.8;
            btn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
            btn.clipsToBounds = YES;
            [btn addTarget:[DAIJokerQuickButtonTarget shared] action:@selector(quickJokerTapped) forControlEvents:UIControlEventTouchUpInside];
            gQuickJokerButton = btn;
        }

        UIView *hostView = profileVC.view;
        UIView *coverHost = DAIFindCoverBannerHostView(profileVC.view, 0);
        if (coverHost && coverHost.userInteractionEnabled) {
            hostView = coverHost;
        }
        if (gQuickJokerButton.superview != hostView) {
            [gQuickJokerButton removeFromSuperview];
            [hostView addSubview:gQuickJokerButton];
        }

        CGFloat safeTop = profileVC.view.safeAreaInsets.top;
        if (safeTop < 20) safeTop = 48;
        CGFloat hostW = hostView.bounds.size.width;
        if (hostW < 100) hostW = [UIScreen mainScreen].bounds.size.width;

        CGFloat btnW = 74.0;
        CGFloat btnH = 30.0;
        CGFloat btnY = (hostView == coverHost && hostView.bounds.size.height > 90)
            ? MAX(safeTop + 48.0, hostView.bounds.size.height - btnH - 14.0)
            : (safeTop + 56.0);
        if (btnY > safeTop + 110.0) btnY = safeTop + 62.0;

        gQuickJokerButton.frame = CGRectMake(hostW - btnW - 14.0, btnY, btnW, btnH);
        gQuickJokerButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
        gQuickJokerButton.hidden = NO;
        [hostView bringSubviewToFront:gQuickJokerButton];
    });
}

#pragma mark - Safe Native UI Hooks (ZERO Global Network Interference!)

static id DAI_Hook_HomeUserGetter(id self, SEL _cmd) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    id realVal = orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;
    if ([DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget) {
        // STRICT GUARD: ONLY substitute on "我" (real root home VC AND realVal actually belongs to realMe!).
        // NEVER hijack other users' profiles (prevents polluting other profiles & "编辑资料/添加朋友" UI overlap)!
        if (DAIIsStrictlyMyHomeVC(self) && DAIIsUserMatchingRealMe(realVal)) {
            if (!gActiveJokerTarget.displayUserModel) {
                gActiveJokerTarget.displayUserModel = DAIBuildDisplayUserModel(gActiveJokerTarget);
            }
            if (gActiveJokerTarget.displayUserModel) {
                return gActiveJokerTarget.displayUserModel;
            }
        }
    }
    return realVal;
}

static void DAI_Hook_ConfigWithContextUserUseCache(id self, SEL _cmd, id ctx, id user, BOOL useCache) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    id effectiveUser = user;
    if ([DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget) {
        // STRICT GUARD 1: If context explicitly says NOT current user, NEVER touch!
        BOOL ctxSaysOther = NO;
        if (ctx) {
            id c1 = DAIJokerKVC(ctx, @"isCurrentUser");
            if ([c1 respondsToSelector:@selector(boolValue)] && ![c1 boolValue]) ctxSaysOther = YES;
            id c2 = DAIJokerKVC(ctx, @"isMine");
            if ([c2 respondsToSelector:@selector(boolValue)] && ![c2 boolValue]) ctxSaysOther = YES;
        }
        // STRICT GUARD 2: Check whether passed `user` actually belongs to realMe
        NSString *realUID = DAIRealCurrentUID();
        NSString *passedUID = DAIJokerStr(DAIJokerKVC(user, @"userID"));
        BOOL userIsOther = (realUID.length > 0 && passedUID.length > 0 && ![passedUID isEqualToString:realUID]);

        // STRICT GUARD 3: Check whether self/view belongs to an other-user profile VC
        BOOL selfIsOtherVC = DAIIsOtherProfileVC(self);
        if (!selfIsOtherVC && [self isKindOfClass:[UIViewController class]] && DAIIsProfileLikeVC(self) && !DAIIsStrictlyMyHomeVC(self)) {
            selfIsOtherVC = YES;
        }
        if (!selfIsOtherVC) {
            id hostVC = DAIJokerKVC(self, @"viewController") ?: DAIJokerKVC(self, @"parentViewController");
            if ([hostVC isKindOfClass:[UIViewController class]] && (DAIIsOtherProfileVC(hostVC) || (DAIIsProfileLikeVC(hostVC) && !DAIIsStrictlyMyHomeVC(hostVC)))) {
                selfIsOtherVC = YES;
            }
        }

        if (!ctxSaysOther && !userIsOther && !selfIsOtherVC) {
            BOOL isMyHeader = DAIIsStrictlyMyHomeVC(self) ||
                              [NSStringFromClass([self class]) containsString:@"MyProfile"] ||
                              (realUID.length > 0 && passedUID.length > 0 && [passedUID isEqualToString:realUID]);
            if (isMyHeader) {
                if (!gActiveJokerTarget.displayUserModel) {
                    gActiveJokerTarget.displayUserModel = DAIBuildDisplayUserModel(gActiveJokerTarget);
                }
                if (gActiveJokerTarget.displayUserModel) {
                    effectiveUser = gActiveJokerTarget.displayUserModel;
                }
            }
        }
    }
    if (orig) {
        ((void (*)(id, SEL, id, id, BOOL))orig)(self, _cmd, ctx, effectiveUser, useCache);
    }
}

static void DAI_Hook_UpdateSocialStats(id self, SEL _cmd, id arg) {
    IMP orig = DAISafeOrigIMP([self class], _cmd, NO);
    if (orig) {
        ((void (*)(id, SEL, id))orig)(self, _cmd, arg);
    }
    if (![DAIJokerProfile isCurrentlyActive] || !gActiveJokerTarget) return;

    UIView *v = [self isKindOfClass:[UIView class]] ? (UIView *)self : nil;
    if (!v) {
        id cell = DAIJokerKVC(self, @"view") ?: DAIJokerKVC(self, @"socialStatisticView");
        if ([cell isKindOfClass:[UIView class]]) v = (UIView *)cell;
    }
    BOOL isMine = NO;
    id mineFlag = DAIJokerKVC(self, @"isCurrentUser") ?: DAIJokerKVC(self, @"isMine");
    if ([mineFlag respondsToSelector:@selector(boolValue)]) {
        isMine = [mineFlag boolValue];
    } else if (v) {
        isMine = DAIViewBelongsToHomeVC(v);
    }
    if (!isMine) return;

    UILabel *praiseLbl = DAIJokerKVC(self, @"praiseLabel");
    UILabel *followLbl = DAIJokerKVC(self, @"followLabel");
    UILabel *fansLbl = DAIJokerKVC(self, @"fansLabel");
    if ([praiseLbl isKindOfClass:[UILabel class]]) praiseLbl.text = DAIJokerFormatCount(gActiveJokerTarget.totalFavorited);
    if ([followLbl isKindOfClass:[UILabel class]]) followLbl.text = DAIJokerFormatCount(gActiveJokerTarget.followingCount);
    if ([fansLbl isKindOfClass:[UILabel class]]) fansLbl.text = DAIJokerFormatCount(gActiveJokerTarget.followerCount);
}

static long long DAIJokerEstimatedPlayCountForModel(id model) {
    if (!model) return 1680;
    id stats = DAIJokerKVC(model, @"statistics");
    long long realPlay = [DAIJokerKVC(stats, @"playCount") longLongValue];
    if (realPlay > 0) return realPlay;
    long long digg = [DAIJokerKVC(stats, @"diggCount") longLongValue];
    if (digg <= 0) digg = [DAIJokerKVC(model, @"diggCount") longLongValue];
    NSString *aid = DAIJokerStr(DAIJokerKVC(model, @"itemID"));
    NSUInteger jitter = (aid.hash % 850) + 120;
    if (digg > 0) {
        return digg * 16 + (long long)jitter;
    }
    return 1200 + (long long)jitter;
}

static BOOL DAIIsHomeVCTopVisibleNow(void) {
    if (!gLastHomeVC || !gLastHomeVC.viewIfLoaded || gLastHomeVC.viewIfLoaded.window == nil) return NO;
    // If user pushed into an other-user profile on top of the tab bar, do NOT treat as "我" visible!
    if (gLastOtherProfileVC && gLastOtherProfileVC.viewIfLoaded && gLastOtherProfileVC.viewIfLoaded.window != nil) {
        return NO;
    }
    return YES;
}

// Variant A: playCount is NSNumber * (@@)
static NSString *DAI_Hook_PlayCountDesc_Obj(id self, SEL _cmd, id playCountObj, id model) {
    id effectiveCount = playCountObj;
    if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow()) {
        long long rawVal = [playCountObj respondsToSelector:@selector(longLongValue)] ? [playCountObj longLongValue] : 0;
        if (rawVal <= 0 && model) {
            effectiveCount = @(DAIJokerEstimatedPlayCountForModel(model));
        }
    }
    if (gOrig_PlayCountDescObj) {
        NSString *res = ((NSString * (*)(id, SEL, id, id))gOrig_PlayCountDescObj)(self, _cmd, effectiveCount, model);
        if (res.length > 0 && ![res isEqualToString:@"0"]) return res;
    }
    if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow() && model) {
        return DAIJokerFormatCount(DAIJokerEstimatedPlayCountForModel(model));
    }
    return @"";
}

// Variant B: playCount is primitive integer (Q@ / q@) — prevents ARC objc_retain crash on integers!
static NSString *DAI_Hook_PlayCountDesc_Int(id self, SEL _cmd, unsigned long long playCount, id model) {
    unsigned long long effectiveCount = playCount;
    if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow()) {
        if (playCount == 0 && model) {
            effectiveCount = (unsigned long long)DAIJokerEstimatedPlayCountForModel(model);
        }
    }
    if (gOrig_PlayCountDescInt) {
        NSString *res = ((NSString * (*)(id, SEL, unsigned long long, id))gOrig_PlayCountDescInt)(self, _cmd, effectiveCount, model);
        if (res.length > 0 && ![res isEqualToString:@"0"]) return res;
    }
    if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow() && model) {
        return DAIJokerFormatCount(DAIJokerEstimatedPlayCountForModel(model));
    }
    return @"";
}

static void DAI_Hook_WorkCellConfig(id self, SEL _cmd, id cell, NSInteger idx, id model) {
    if ([DAIJokerProfile isCurrentlyActive] && model && DAIIsHomeVCTopVisibleNow()) {
        id stats = DAIJokerKVC(model, @"statistics");
        if (stats) {
            long long pc = [DAIJokerKVC(stats, @"playCount") longLongValue];
            if (pc <= 0) {
                long long est = DAIJokerEstimatedPlayCountForModel(model);
                DAIJokerSafeSetKVC(stats, @"playCount", @(est));
            }
        }
    }
    if (gOrig_WorkCellConfig) {
        ((void (*)(id, SEL, id, NSInteger, id))gOrig_WorkCellConfig)(self, _cmd, cell, idx, model);
    }
}

static BOOL DAIHomeVCHasTaggedWorkDC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 6) return NO;
    id dc = DAIJokerKVC(vc, @"dataController") ?: DAIJokerKVC(vc, @"postWorkDataController");
    if (dc && [objc_getAssociatedObject(dc, &kDAIAssocIsMyHomeWorkDCKey) boolValue]) {
        return YES;
    }
    NSMutableArray<UIViewController *> *children = [NSMutableArray arrayWithArray:vc.childViewControllers];
    for (NSString *tabKey in @[@"tabContainerVC", @"mergedTabContainerVC", @"currentTabVC", @"postWorkVC"]) {
        id obj = DAIJokerKVC(vc, tabKey);
        if ([obj isKindOfClass:[UIViewController class]] && ![children containsObject:obj]) {
            [children addObject:obj];
        }
    }
    for (UIViewController *c in children) {
        if (DAIHomeVCHasTaggedWorkDC(c, depth + 1)) return YES;
    }
    return NO;
}

static void DAI_Hook_PullRefreshWithType(id self, SEL _cmd, NSInteger type, id completion) {
    if ([DAIJokerProfile isCurrentlyActive] && !gProgrammaticRefresh) {
        BOOL isHomeRefresh = NO;
        id pageCtx = DAIJokerKVC(self, @"pageContext") ?: DAIJokerKVC(self, @"context");
        id mineFlag = DAIJokerKVC(pageCtx, @"isCurrentUser") ?: DAIJokerKVC(self, @"isCurrentUser");
        if (mineFlag && [mineFlag respondsToSelector:@selector(boolValue)]) {
            isHomeRefresh = [mineFlag boolValue];
        } else {
            isHomeRefresh = DAIIsHomeVCTopVisibleNow();
        }
        if (isHomeRefresh && DAIIsHomeVCTopVisibleNow() && ![DAIConfig shared].jokerPullRefreshRestore) {
            // Keep Joker active! Pass completion untouched (zero block-signature risk) and re-sync header/filter after async refresh
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow()) {
                    DAIRefreshNativeHomeProfileWithForceReset(NO);
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([DAIJokerProfile isCurrentlyActive] && DAIIsHomeVCTopVisibleNow()) {
                    DAIRefreshNativeHomeProfileWithForceReset(NO);
                }
            });
        }
    }
    if (gOrig_PullRefreshWithType) {
        ((void (*)(id, SEL, NSInteger, id))gOrig_PullRefreshWithType)(self, _cmd, type, completion);
    }
}

static void DAI_Hook_PullScrollWillEndDragging(id self, SEL _cmd, UIScrollView *scrollView, CGPoint velocity, CGPoint *targetContentOffset) {
    if ([DAIJokerProfile isCurrentlyActive] && !gProgrammaticRefresh && [scrollView isKindOfClass:[UIScrollView class]]) {
        if ([DAIConfig shared].jokerPullRefreshRestore) {
            // CRITICAL: Douyin "我" profile scrollView has a large adjustedContentInset.top (~300pt header)!
            // Measure TRUE pull-down overshoot past resting top (-adjustedContentInset.top), AND require velocity.y <= 0.1
            // so swiping UP to scroll down works NEVER triggers restore!
            CGFloat restingTopY = -scrollView.adjustedContentInset.top;
            CGFloat pullDownOvershoot = restingTopY - scrollView.contentOffset.y;
            if (pullDownOvershoot > 90.0 && velocity.y <= 0.1 && DAIViewBelongsToHomeVC(scrollView)) {
                [DAIJokerProfile restoreOriginalProfileWithToast:YES];
            }
        }
        if ([DAIJokerProfile isCurrentlyActive] && gLastHomeVC) {
            DAISyncHomeStickyNavTitle(gLastHomeVC);
        }
    }
    if (gOrig_PullScrollWillEndDragging) {
        ((void (*)(id, SEL, UIScrollView *, CGPoint, CGPoint *))gOrig_PullScrollWillEndDragging)(self, _cmd, scrollView, velocity, targetContentOffset);
    }
}

static void DAI_Hook_VCViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_VCViewDidAppear) {
        ((void (*)(id, SEL, BOOL))gOrig_VCViewDidAppear)(self, _cmd, animated);
    }
    [DAILongPressInjector attachToPanelIfNeeded:(UIViewController *)self];
    if (DAIIsStrictlyMyHomeVC(self)) {
        gLastHomeVC = (UIViewController *)self;
        DAIShowQuickJokerButtonOnProfileVC(nil);
        if ([DAIJokerProfile isCurrentlyActive] && gActiveJokerTarget && !gProgrammaticRefresh) {
            NSString *wantKey = gActiveJokerTarget.uid.length > 0 ? gActiveJokerTarget.uid : gActiveJokerTarget.nickname;
            BOOL alreadyTagged = DAIHomeVCHasTaggedWorkDC((UIViewController *)self, 0);
            BOOL needFullReset = (!alreadyTagged || gAppliedTargetUIDOnHomeVC == nil || ![gAppliedTargetUIDOnHomeVC isEqualToString:wantKey]);
            gProgrammaticRefresh = YES;
            gAppliedTargetUIDOnHomeVC = wantKey;
            DAITriggerNativeRefreshOnVC((UIViewController *)self, 0, needFullReset);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                gProgrammaticRefresh = NO;
            });
        }
    } else if (DAIIsOtherProfileVC(self) || (DAIIsProfileLikeVC(self) && !DAIIsStrictlyMyHomeVC(self))) {
        gLastOtherProfileVC = (UIViewController *)self;
        DAIShowQuickJokerButtonOnProfileVC((UIViewController *)self);
        __weak UIViewController *weakProfileVC = (UIViewController *)self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakProfileVC && weakProfileVC == gLastOtherProfileVC) {
                DAIShowQuickJokerButtonOnProfileVC(weakProfileVC);
            }
        });
    }
}

static void DAI_Hook_VCViewWillDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrig_VCViewWillDisappear) {
        ((void (*)(id, SEL, BOOL))gOrig_VCViewWillDisappear)(self, _cmd, animated);
    }
    if (gLastOtherProfileVC == self) {
        gLastOtherProfileVC = nil;
        DAIShowQuickJokerButtonOnProfileVC(nil);
    }
}

#pragma mark - Confirmation Sheet Before Activating

static void DAIPresentJokerConfirmForTarget(DAIJokerTarget *target, UIViewController *presenter, void (^ _Nullable onActivated)(void)) {
    if (!target || !presenter) return;
    NSString *msg = [NSString stringWithFormat:
        @"昵称：%@\n抖音号：%@\n获赞 %@ · 关注 %@ · 粉丝 %@ · 作品 %lld\n\n开启后将保留抖音原生「我」主页界面，仅在本机展示层替换为对方资料与作品列表，不改服务器真实资料、不影响真实刷视频/点赞/关注/私信。\n\n恢复方式：在「我」主页下拉刷新 / 设置关闭 / 重启自动恢复。",
        target.nickname,
        target.uniqueId.length > 0 ? target.uniqueId : (target.uid.length > 0 ? target.uid : @"未公开"),
        DAIJokerFormatCount(target.totalFavorited),
        DAIJokerFormatCount(target.followingCount),
        DAIJokerFormatCount(target.followerCount),
        target.awemeCount];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"✦ 确认伪装主页目标"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"确认伪装" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        gActiveJokerTarget = target;
        gActiveJokerTarget.displayUserModel = DAIBuildDisplayUserModel(target);
        [[NSUserDefaults standardUserDefaults] setObject:[target toDictionary] forKey:kDAIJokerTargetKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
        [DAIConfig shared].jokerEnabled = YES;
        DAIRefreshNativeHomeProfile();
        DAIJokerShowToast([NSString stringWithFormat:@"✦ 已伪装为「%@」，切到「我」查看原生主页", target.nickname]);
        if (onActivated) onActivated();
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:ac animated:YES completion:nil];
}

#pragma mark - Public API

@implementation DAIJokerProfile

+ (void)install {
    if (gJokerHooksInstalled) return;
    gJokerHooksInstalled = YES;

    if ([DAIConfig shared].jokerAutoRestoreOnRestart) {
        // ONLY clear the active disguise target on restart — KEEP jokerEnabled switch ON so user doesn't have to re-enable it!
        gActiveJokerTarget = nil;
        gAppliedTargetUIDOnHomeVC = nil;
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kDAIJokerTargetKey];
    } else if ([DAIConfig shared].jokerEnabled && [DAIConfig shared].hasAcceptedJokerDisclaimer) {
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kDAIJokerTargetKey];
        gActiveJokerTarget = [DAIJokerTarget fromDictionary:saved];
    }

    // 1. UIViewController lifecycle (strictly ABI-verified!)
    gOrig_VCViewDidAppear = DAISafeSwizzle([UIViewController class], @selector(viewDidAppear:), NO, 'v', "B", (IMP)DAI_Hook_VCViewDidAppear);
    gOrig_VCViewWillDisappear = DAISafeSwizzle([UIViewController class], @selector(viewWillDisappear:), NO, 'v', "B", (IMP)DAI_Hook_VCViewWillDisappear);

    // 2. Native "我" Profile Header & Model Layer Hooks (strictly ABI-verified!)
    for (NSString *clsName in @[@"AWEUserHomeViewControllerV2", @"AWEUserHomeViewController", @"AWEProfileHeaderMyProfileViewController"]) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        DAISafeSwizzle(cls, NSSelectorFromString(@"user"), NO, '@', "", (IMP)DAI_Hook_HomeUserGetter);
        DAISafeSwizzle(cls, NSSelectorFromString(@"userModel"), NO, '@', "", (IMP)DAI_Hook_HomeUserGetter);
        DAISafeSwizzle(cls, NSSelectorFromString(@"userForTabVC"), NO, '@', "", (IMP)DAI_Hook_HomeUserGetter);
        DAISafeSwizzle(cls, NSSelectorFromString(@"configWithContext:user:useCache:"), NO, 'v', "@@B", (IMP)DAI_Hook_ConfigWithContextUserUseCache);
    }

    for (NSString *clsName in @[@"AWEProfileBaseHeaderSectionController", @"AWEProfileHeaderSocialStatisticSectionControllerV2", @"AWEProfileCommonComponent"]) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        DAISafeSwizzle(cls, NSSelectorFromString(@"configWithContext:user:useCache:"), NO, 'v', "@@B", (IMP)DAI_Hook_ConfigWithContextUserUseCache);
    }

    for (NSString *clsName in @[@"AWEProfileHeaderSocialStatisticSectionControllerV2", @"AWEProfileSocialStatisticView", @"AWEProfileSocialStatisticViewV2"]) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        DAISafeSwizzle(cls, NSSelectorFromString(@"p_updateSocialStatisticContent:"), NO, 'v', "@", (IMP)DAI_Hook_UpdateSocialStats);
    }

    // 3. Native Pull-to-Refresh Restore on "我" (strictly ABI-verified!)
    Class pullCls = NSClassFromString(@"AWEProfilePullRefreshComponent");
    if (pullCls) {
        gOrig_PullRefreshWithType = DAISafeSwizzle(pullCls, NSSelectorFromString(@"refreshWithType:completion:"), NO, 'v', "q@", (IMP)DAI_Hook_PullRefreshWithType);
        gOrig_PullScrollWillEndDragging = DAISafeSwizzle(pullCls, NSSelectorFromString(@"scrollViewWillEndDraggingWithScrollView:withVelocity:targetContentOffset:"), NO, 'v', "@Pp", (IMP)DAI_Hook_PullScrollWillEndDragging);
    }

    // 4. Play Count display for imitated works on "我" (Dual ABI-Safe: supports BOTH unsigned long long and NSNumber*!)
    Class utilCls = NSClassFromString(@"AWEProfileUtilities");
    if (utilCls) {
        SEL pcSel = NSSelectorFromString(@"playCountDescWithPlayCount:forModel:");
        gOrig_PlayCountDescInt = DAISafeSwizzle(utilCls, pcSel, YES, '@', "q@", (IMP)DAI_Hook_PlayCountDesc_Int);
        if (!gOrig_PlayCountDescInt) {
            gOrig_PlayCountDescObj = DAISafeSwizzle(utilCls, pcSel, YES, '@', "@@", (IMP)DAI_Hook_PlayCountDesc_Obj);
        }
    }
    Class workCellCls = NSClassFromString(@"AWEDetailAwemeCollectionViewCell");
    if (workCellCls) {
        gOrig_WorkCellConfig = DAISafeSwizzle(workCellCls, NSSelectorFromString(@"configCell:index:model:"), NO, 'v', "@q@", (IMP)DAI_Hook_WorkCellConfig);
    }

    // 5. Scoped /aweme/v1/aweme/post/ param redirect (ONLY when Joker is active & requesting realMe's posts!) + playCount fill
    DAIInstallPostWorkNetworkAndStatsHooks();
}

+ (void)syncWithConfig {
    if (![DAIConfig shared].jokerEnabled) {
        BOOL wasDisguised = (gActiveJokerTarget != nil);
        gActiveJokerTarget = nil;
        gAppliedTargetUIDOnHomeVC = nil;
        DAIShowQuickJokerButtonOnProfileVC(nil);
        if (wasDisguised) {
            DAIRefreshNativeHomeProfile();
        }
    } else if (gActiveJokerTarget) {
        gActiveJokerTarget.displayUserModel = DAIBuildDisplayUserModel(gActiveJokerTarget);
        DAIRefreshNativeHomeProfile();
    } else if (gLastOtherProfileVC) {
        DAIShowQuickJokerButtonOnProfileVC(gLastOtherProfileVC);
    }
}

+ (BOOL)isCurrentlyActive {
    return [DAIConfig shared].hasAcceptedJokerDisclaimer && [DAIConfig shared].jokerEnabled && gActiveJokerTarget != nil;
}

+ (nullable NSString *)activeTargetSummary {
    if (![self isCurrentlyActive]) return nil;
    return [NSString stringWithFormat:@"%@（%@）",
            gActiveJokerTarget.nickname,
            gActiveJokerTarget.uniqueId.length > 0 ? gActiveJokerTarget.uniqueId : gActiveJokerTarget.uid];
}

+ (void)restoreOriginalProfileWithToast:(BOOL)showToast {
    BOOL wasActive = [self isCurrentlyActive];
    // CRITICAL: Keep [DAIConfig shared].jokerEnabled untouched! Only clear the active disguise target
    // so the user can disguise again anytime without re-enabling the switch!
    gActiveJokerTarget = nil;
    gAppliedTargetUIDOnHomeVC = nil;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kDAIJokerTargetKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (wasActive) {
        DAIRefreshNativeHomeProfile();
        if (showToast) {
            DAIJokerShowToast(@"✦ 已恢复本人真实主页（伪装主页开关仍保持开启）");
        }
    }
}

+ (void)triggerFromCurrentScreenAuthor {
    UIViewController *topVC = [DAIVideoExtractor topMostViewController];
    if (!topVC) return;
    if (![DAIConfig shared].hasAcceptedJokerDisclaimer) {
        [self presentDisclaimerGateFromViewController:topVC onAccepted:^{
            [DAIConfig shared].jokerEnabled = YES;
            [self triggerFromCurrentScreenAuthor];
        }];
        return;
    }

    id liveUser = DAIExtractUserModelFromVC(gLastOtherProfileVC) ?: DAIExtractUserModelFromVC(topVC);
    if (liveUser) {
        NSString *realUID = DAIRealCurrentUID();
        NSString *uID = DAIJokerStr(DAIJokerKVC(liveUser, @"userID"));
        if (realUID.length == 0 || ![uID isEqualToString:realUID]) {
            DAIJokerTarget *t = DAITargetFromUserModel(liveUser);
            if (t) {
                if (t.followerCount == 0 && t.totalFavorited == 0 && t.secUid.length > 0) {
                    [self fetchProfileBySecUid:t.secUid uid:t.uid presenter:topVC onActivated:nil];
                } else {
                    DAIPresentJokerConfirmForTarget(t, topVC, nil);
                }
                return;
            }
        }
    }

    DAIVideoContext *ctx = [DAIVideoExtractor extractMetadataOnlyContext];
    id author = DAIJokerKVC(ctx.rawAwemeModel, @"author");
    if (author) {
        DAIJokerTarget *t = DAITargetFromUserModel(author);
        if (t && (t.secUid.length > 0 || t.uid.length > 0)) {
            [self fetchProfileBySecUid:t.secUid uid:t.uid presenter:topVC onActivated:nil];
            return;
        }
    }

    [self promptTargetInputFromViewController:topVC onActivated:nil];
}

+ (void)promptTargetInputFromViewController:(UIViewController *)presenter onActivated:(nullable void (^)(void))onActivated {
    if (!presenter) return;
    if (![DAIConfig shared].hasAcceptedJokerDisclaimer) {
        [self presentDisclaimerGateFromViewController:presenter onAccepted:^{
            [DAIConfig shared].jokerEnabled = YES;
            [self promptTargetInputFromViewController:presenter onActivated:onActivated];
        }];
        return;
    }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"✦ 伪装主页 · 选择目标主页"
                                                                message:@"输入目标账号的抖音号，或粘贴对方个人主页分享链接（本机原生 UI 渲染替换，不影响真实账号）："
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"抖音号 或 https://v.douyin.com/...";
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"识别并预览" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSString *input = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (input.length == 0) return;
        [self resolveTargetInput:input presenter:presenter onActivated:onActivated];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:ac animated:YES completion:nil];
}

#pragma mark - Resolve Douyin ID / Share Link

+ (void)resolveTargetInput:(NSString *)input presenter:(UIViewController *)presenter onActivated:(nullable void (^)(void))onActivated {
    DAIJokerShowToast(@"正在解析目标账号资料…");

    NSRegularExpression *urlRx = [NSRegularExpression regularExpressionWithPattern:@"https?://[^\\s\\u4e00-\\u9fa5]+" options:0 error:nil];
    NSTextCheckingResult *urlMatch = [urlRx firstMatchInString:input options:0 range:NSMakeRange(0, input.length)];
    if (urlMatch) {
        NSString *urlStr = [input substringWithRange:urlMatch.range];
        NSString *directSec = [self extractSecUidFromURLString:urlStr];
        if (directSec.length > 0) {
            [self fetchProfileBySecUid:directSec uid:@"" presenter:presenter onActivated:onActivated];
            return;
        }
        NSURL *u = [NSURL URLWithString:urlStr];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.protocolClasses = @[];
        cfg.timeoutIntervalForRequest = 12.0;
        NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
        [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)" forHTTPHeaderField:@"User-Agent"];
        [[sess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            [sess finishTasksAndInvalidate];
            NSString *finalURL = resp.URL.absoluteString ?: @"";
            NSString *sec = [self extractSecUidFromURLString:finalURL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (sec.length > 0) {
                    [self fetchProfileBySecUid:sec uid:@"" presenter:presenter onActivated:onActivated];
                } else {
                    DAIJokerShowToast(@"未从分享链接中解析到用户主页标识，请确认是个人主页链接");
                }
            });
        }] resume];
        return;
    }

    if ([input hasPrefix:@"MS4w"]) {
        [self fetchProfileBySecUid:input uid:@"" presenter:presenter onActivated:onActivated];
        return;
    }

    Class searchMgrCls = NSClassFromString(@"AWESearchUserManager");
    SEL fetchSel = NSSelectorFromString(@"fetchUsersWithKeyword:cursor:isPullToRefresh:completion:");
    if (searchMgrCls) {
        id mgr = [[searchMgrCls alloc] init];
        if ([mgr respondsToSelector:fetchSel]) {
            @try {
                void (^cb)(id, NSError *) = ^(id resp, NSError *err) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSArray *users = nil;
                        if ([resp isKindOfClass:[NSArray class]]) {
                            users = resp;
                        } else {
                            users = DAIJokerKVC(resp, @"userList") ?: DAIJokerKVC(resp, @"dataList") ?: DAIJokerKVC(mgr, @"userList");
                        }
                        id best = nil;
                        for (id entry in users) {
                            id u = DAIJokerKVC(entry, @"userInfo") ?: entry;
                            NSString *uniq = DAIJokerStr(DAIJokerKVC(u, @"uniqueID"));
                            NSString *sh = DAIJokerStr(DAIJokerKVC(u, @"shortID"));
                            if ([uniq.lowercaseString isEqualToString:input.lowercaseString] || [sh isEqualToString:input]) {
                                best = u;
                                break;
                            }
                            if (!best && DAIJokerStr(DAIJokerKVC(u, @"userID")).length > 0) best = u;
                        }
                        if (best) {
                            NSString *sec = DAIJokerStr(DAIJokerKVC(best, @"secUserID"));
                            NSString *uid = DAIJokerStr(DAIJokerKVC(best, @"userID"));
                            if (sec.length > 0 || uid.length > 0) {
                                [self fetchProfileBySecUid:sec uid:uid presenter:presenter onActivated:onActivated];
                                return;
                            }
                        }
                        [self searchUserViaNetworkKeyword:input presenter:presenter onActivated:onActivated];
                    });
                };
                ((void (*)(id, SEL, NSString *, NSNumber *, BOOL, id))objc_msgSend)(mgr, fetchSel, input, @(0), YES, cb);
                return;
            } @catch (NSException *e) {}
        }
    }

    [self searchUserViaNetworkKeyword:input presenter:presenter onActivated:onActivated];
}

+ (void)searchUserViaNetworkKeyword:(NSString *)keyword presenter:(UIViewController *)presenter onActivated:(nullable void (^)(void))onActivated {
    NSDictionary *params = @{
        @"keyword": keyword ?: @"",
        @"cursor": @"0",
        @"count": @"10",
        @"type": @"1",
        @"search_source": @"normal_search"
    };
    DAIAWENetworkGet(@"https://aweme.snssdk.com/aweme/v1/discover/search/", params, nil, ^(id resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary *dict = [resp isKindOfClass:[NSDictionary class]] ? resp : nil;
            NSArray *list = [dict[@"user_list"] isKindOfClass:[NSArray class]] ? dict[@"user_list"] : nil;
            NSDictionary *best = nil;
            for (NSDictionary *entry in list) {
                NSDictionary *u = [entry[@"user_info"] isKindOfClass:[NSDictionary class]] ? entry[@"user_info"] : entry;
                if (![u isKindOfClass:[NSDictionary class]]) continue;
                NSString *uniq = DAIJokerStr(u[@"unique_id"]);
                NSString *sh = DAIJokerStr(u[@"short_id"]);
                if ([uniq.lowercaseString isEqualToString:keyword.lowercaseString] || [sh isEqualToString:keyword]) {
                    best = u;
                    break;
                }
                if (!best) best = u;
            }
            if (best) {
                NSString *sec = DAIJokerStr(best[@"sec_uid"]);
                NSString *uid = DAIJokerStr(best[@"uid"]);
                [self fetchProfileBySecUid:sec uid:uid presenter:presenter onActivated:onActivated];
            } else {
                DAIJokerShowToast(@"未查到该抖音号，建议直接点开对方主页点击封面右上角「✦ 伪装」按钮");
            }
        });
    });
}

+ (void)fetchProfileBySecUid:(NSString *)secUid uid:(NSString *)uid presenter:(UIViewController *)presenter onActivated:(nullable void (^)(void))onActivated {
    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    if (secUid.length > 0) params[@"sec_user_id"] = secUid;
    if (uid.length > 0) params[@"user_id"] = uid;
    params[@"source"] = @"other_profile";

    Class respModelCls = NSClassFromString(@"AWEUserProfileResponseModel") ?: NSClassFromString(@"AWEProfileResponseModel");
    DAIAWENetworkGet(@"https://aweme.snssdk.com/aweme/v1/user/profile/other/", params, respModelCls, ^(id resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            DAIJokerTarget *target = nil;
            if ([resp isKindOfClass:[NSDictionary class]]) {
                NSDictionary *u = resp[@"user"];
                target = DAITargetFromJSONUserDict(u, nil);
            } else if (resp) {
                id userObj = DAIJokerKVC(resp, @"user") ?: resp;
                target = DAITargetFromUserModel(userObj);
            }
            if (target) {
                DAIPresentJokerConfirmForTarget(target, presenter, onActivated);
            } else {
                DAIAWENetworkGet(@"https://aweme.snssdk.com/aweme/v1/user/profile/other/", params, nil, ^(id jsonResp, NSError *err2) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSDictionary *u = [jsonResp isKindOfClass:[NSDictionary class]] ? jsonResp[@"user"] : nil;
                        DAIJokerTarget *t2 = DAITargetFromJSONUserDict(u, nil);
                        if (t2) {
                            DAIPresentJokerConfirmForTarget(t2, presenter, onActivated);
                        } else {
                            DAIJokerShowToast(@"未能拉取对方资料，请直接打开对方主页后点击封面右上角「✦ 伪装」");
                        }
                    });
                });
            }
        });
    });
}

+ (NSString *)extractSecUidFromURLString:(NSString *)urlStr {
    if (urlStr.length == 0) return @"";
    NSRegularExpression *rx1 = [NSRegularExpression regularExpressionWithPattern:@"/user/([A-Za-z0-9_\\-]+)" options:0 error:nil];
    NSTextCheckingResult *m1 = [rx1 firstMatchInString:urlStr options:0 range:NSMakeRange(0, urlStr.length)];
    if (m1 && m1.numberOfRanges > 1) return [urlStr substringWithRange:[m1 rangeAtIndex:1]];

    NSRegularExpression *rx2 = [NSRegularExpression regularExpressionWithPattern:@"sec_uid=([A-Za-z0-9_\\-%]+)" options:0 error:nil];
    NSTextCheckingResult *m2 = [rx2 firstMatchInString:urlStr options:0 range:NSMakeRange(0, urlStr.length)];
    if (m2 && m2.numberOfRanges > 1) return [[urlStr substringWithRange:[m2 rangeAtIndex:1]] stringByRemovingPercentEncoding] ?: @"";
    return @"";
}

#pragma mark - Mandatory Typed Compliance Gate for Joker Mode (v1.0.2)

+ (void)presentDisclaimerGateFromViewController:(UIViewController *)presenter onAccepted:(nullable void (^)(void))onAccepted {
    if (!presenter) return;
    if ([DAIConfig shared].hasAcceptedJokerDisclaimer) {
        if (onAccepted) onAccepted();
        return;
    }

    NSString * const requiredPhrase = @"我已知晓伪装主页仅限本机娱乐，严禁冒充他人，一切后果自负";

    UIViewController *gateVC = [[UIViewController alloc] init];
    gateVC.modalPresentationStyle = UIModalPresentationOverFullScreen;
    gateVC.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    gateVC.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [DAITheme canvasBg];
    card.layer.cornerRadius = 20.0;
    card.layer.borderWidth = 1.1;
    card.layer.borderColor = [[DAITheme coralDanger] colorWithAlphaComponent:0.65].CGColor;
    card.clipsToBounds = YES;
    [gateVC.view addSubview:card];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:gateVC.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:gateVC.view.centerYAnchor constant:-24.0],
        [card.widthAnchor constraintEqualToAnchor:gateVC.view.widthAnchor multiplier:0.90],
        [card.widthAnchor constraintLessThanOrEqualToConstant:380.0]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10.0;
    [card addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:18.0],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16.0],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0]
    ]];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = @"✦ 「伪装主页」专项免责确认";
    titleLbl.font = [UIFont boldSystemFontOfSize:17.5];
    titleLbl.textColor = [DAITheme amberLightText];
    titleLbl.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:titleLbl];

    UILabel *warnLbl = [[UILabel alloc] init];
    warnLbl.numberOfLines = 0;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.lineSpacing = 4.0;
    NSString *body = @"1. 本功能仅在当前设备界面展示层模拟目标主页视觉效果，绝不修改服务器真实账号资料或他人所见页面；\n"
                     @"2. 仅供个人正当娱乐、测试与学习研究，严禁利用截图或录屏冒充他人身份、误导他人、进行欺骗、诈骗、交易背书或任何违法违规行为；\n"
                     @"3. 使用本功能所引发的一切法律责任、平台风控后果及纠纷均由使用者本人独立承担，插件作者不承担任何责任；\n"
                     @"4. 未完成下方手动确认仅锁定「伪装主页」功能，插件其他全部功能（作品数据、长按菜单、无水印保存、防撤回、AI 分析等）均可正常使用。";
    warnLbl.attributedText = [[NSAttributedString alloc] initWithString:body attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12.8],
        NSForegroundColorAttributeName: [DAITheme primaryText],
        NSParagraphStyleAttributeName: ps
    }];
    [stack addArrangedSubview:warnLbl];

    UIView *phraseBox = [[UIView alloc] init];
    phraseBox.backgroundColor = [[DAITheme coralDanger] colorWithAlphaComponent:0.12];
    phraseBox.layer.cornerRadius = 10.0;
    phraseBox.layer.borderWidth = 0.8;
    phraseBox.layer.borderColor = [[DAITheme coralDanger] colorWithAlphaComponent:0.45].CGColor;

    UILabel *phraseLbl = [[UILabel alloc] init];
    phraseLbl.translatesAutoresizingMaskIntoConstraints = NO;
    phraseLbl.numberOfLines = 0;
    phraseLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    phraseLbl.textColor = [DAITheme coralDanger];
    phraseLbl.text = [NSString stringWithFormat:@"请完整手动输入下方确认语句（需阅读满 10 秒）：\n%@", requiredPhrase];
    [phraseBox addSubview:phraseLbl];
    [NSLayoutConstraint activateConstraints:@[
        [phraseLbl.topAnchor constraintEqualToAnchor:phraseBox.topAnchor constant:8],
        [phraseLbl.bottomAnchor constraintEqualToAnchor:phraseBox.bottomAnchor constant:-8],
        [phraseLbl.leadingAnchor constraintEqualToAnchor:phraseBox.leadingAnchor constant:10],
        [phraseLbl.trailingAnchor constraintEqualToAnchor:phraseBox.trailingAnchor constant:-10]
    ]];
    [stack addArrangedSubview:phraseBox];

    UITextField *tf = [[UITextField alloc] init];
    tf.backgroundColor = [DAITheme cardBg];
    tf.textColor = [DAITheme primaryText];
    tf.font = [UIFont systemFontOfSize:13.5];
    tf.layer.cornerRadius = 10.0;
    tf.layer.borderWidth = 1.0;
    tf.layer.borderColor = [DAITheme cardBorder].CGColor;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"在此逐字输入上方红色确认语句…" attributes:@{
        NSForegroundColorAttributeName: [DAITheme secondaryText]
    }];
    [tf.heightAnchor constraintEqualToConstant:40.0].active = YES;
    [stack addArrangedSubview:tf];

    UILabel *hintLbl = [[UILabel alloc] init];
    hintLbl.font = [UIFont systemFontOfSize:11.5];
    hintLbl.textColor = [DAITheme secondaryText];
    hintLbl.textAlignment = NSTextAlignmentCenter;
    hintLbl.text = @"需等待倒计时结束并逐字匹配上方声明后方可解锁";
    [stack addArrangedSubview:hintLbl];

    UIButton *confirmBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    confirmBtn.backgroundColor = [DAITheme amberAccent];
    [confirmBtn setTitleColor:[UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0] forState:UIControlStateNormal];
    confirmBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.5];
    confirmBtn.layer.cornerRadius = 12.0;
    confirmBtn.enabled = NO;
    confirmBtn.alpha = 0.42;
    [confirmBtn setTitle:@"请先阅读声明 (10秒)" forState:UIControlStateNormal];
    [confirmBtn.heightAnchor constraintEqualToConstant:44.0].active = YES;
    [stack addArrangedSubview:confirmBtn];

    UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelBtn setTitle:@"暂不使用伪装主页（不影响其他功能）" forState:UIControlStateNormal];
    [cancelBtn setTitleColor:[DAITheme secondaryText] forState:UIControlStateNormal];
    cancelBtn.titleLabel.font = [UIFont systemFontOfSize:13.0];
    [cancelBtn.heightAnchor constraintEqualToConstant:32.0].active = YES;
    [stack addArrangedSubview:cancelBtn];

    __block NSInteger secondsLeft = 10;
    __block NSTimer *timer = nil;
    __weak UIViewController *weakGate = gateVC;
    __weak UITextField *weakTF = tf;
    __weak UIButton *weakConfirm = confirmBtn;
    __weak UILabel *weakHint = hintLbl;

    void (^refreshState)(void) = ^{
        NSString *entered = [(weakTF.text ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL matched = [entered isEqualToString:requiredPhrase];
        BOOL ready = (secondsLeft <= 0 && matched);
        weakConfirm.enabled = ready;
        weakConfirm.alpha = ready ? 1.0 : 0.42;
        if (secondsLeft > 0) {
            [weakConfirm setTitle:[NSString stringWithFormat:@"请先仔细阅读 (%ld秒)", (long)secondsLeft] forState:UIControlStateNormal];
        } else if (!matched) {
            [weakConfirm setTitle:@"请完整输入上方确认语句" forState:UIControlStateNormal];
        } else {
            [weakConfirm setTitle:@"✅ 我已知晓并解锁「伪装主页」" forState:UIControlStateNormal];
        }
        if (entered.length == 0) {
            weakHint.textColor = [DAITheme secondaryText];
            weakHint.text = @"需等待倒计时结束并逐字匹配上方声明后方可解锁";
        } else if (matched) {
            weakHint.textColor = [DAITheme emeraldAccent];
            weakHint.text = secondsLeft > 0 ? @"✅ 语句已匹配，等待阅读倒计时结束即可确认" : @"✅ 校验通过，可点击下方按钮解锁";
        } else {
            weakHint.textColor = [DAITheme coralDanger];
            weakHint.text = [NSString stringWithFormat:@"尚未完全匹配（已输入 %lu / %lu 字，请核对标点）", (unsigned long)entered.length, (unsigned long)requiredPhrase.length];
        }
    };

    // Observe text field changes via NotificationCenter (clean block without extra helper class!)
    __block id textObs = [[NSNotificationCenter defaultCenter] addObserverForName:UITextFieldTextDidChangeNotification
                                                                           object:tf
                                                                            queue:[NSOperationQueue mainQueue]
                                                                       usingBlock:^(NSNotification * _Nonnull note) {
        refreshState();
    }];

    // Button actions via tiny associated block targets (iOS 14 safe via UIAction!)
    [confirmBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull action) {
        if (timer) { [timer invalidate]; timer = nil; }
        if (textObs) { [[NSNotificationCenter defaultCenter] removeObserver:textObs]; textObs = nil; }
        [DAIConfig shared].hasAcceptedJokerDisclaimer = YES;
        [weakGate dismissViewControllerAnimated:YES completion:^{
            if (onAccepted) onAccepted();
        }];
    }] forControlEvents:UIControlEventTouchUpInside];

    [cancelBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull action) {
        if (timer) { [timer invalidate]; timer = nil; }
        if (textObs) { [[NSNotificationCenter defaultCenter] removeObserver:textObs]; textObs = nil; }
        [weakGate dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];

    timer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull t) {
        secondsLeft--;
        if (secondsLeft <= 0) {
            secondsLeft = 0;
            [t invalidate];
            timer = nil;
        }
        refreshState();
    }];

    [presenter presentViewController:gateVC animated:YES completion:nil];
}

@end
