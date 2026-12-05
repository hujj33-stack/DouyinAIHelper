#import "DAILiveLocalGift.h"
#import "DAIConfig.h"
#import "DAITheme.h"
#import "DAISafeHook.h"
#import "DAIVideoExtractor.h"
#import "DAIJokerProfile.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <string.h>

#pragma mark - Global Runtime State

static BOOL gDAILiveGiftInstalled = NO;
static NSMutableArray<NSString *> *gDAILiveGiftHookLogs = nil;
static os_unfair_lock gDAILiveGiftLock = OS_UNFAIR_LOCK_INIT;

static __weak id gActiveLiveDispatcher = nil;
static __weak id gLastGiftStore = nil;
static __weak id gActiveGiftAnimRouter = nil;
static id gLastRoomCommonTemplate = nil;
static id gLastRoomAnchorUser = nil;
static id gLastRoomGiftMsgTemplate = nil;
static id gLastBigGiftMsgTemplate = nil;
static id gLastRoomMemberMsgTemplate = nil;
static id gLastVipMemberMsgTemplate = nil;
static id gLastRoomUserSeqMsgTemplate = nil;
static id gHarvestedHighPayGrade = nil;
static NSInteger gHarvestedHighPayGradeLevel = 0;
static id gHarvestedWealthBadgeImage = nil;
static NSInteger gHarvestedWealthBadgeLevel = 0;
static NSString *gHarvestedPayGradeIconURLSample = nil;
static NSArray<NSString *> *gPayGradeImagePropNames = nil;
static NSArray<NSString *> *gEffectConfigImagePropNames = nil;
static NSArray<NSString *> *gPublicAreaBadgePropNames = nil;
static NSString *gUserBadgePropsSummary = nil;
static NSString *gHonorClassesSummary = nil;
static NSString *gEntranceVMPropsSummary = nil;
static NSString *gDSLBadgePropsSummary = nil;
static NSString *gBadgeMapClassName = nil;
static __thread BOOL gDAILGInPublicBadgeHook = NO;
static NSString *gLastTappedGiftArgClass = nil;
static NSString *gLastDispatchedGiftSummary = nil;
static NSString *gLastRealGiftSampleDesc = nil;
static NSString *gAnimRouterMethodsSummary = nil;
static NSMutableSet<NSString *> *gSeenLiveMsgClasses = nil;
static const char kDAIAssocIsOurFakeMsgKey = 0;
static const char kDAIAssocPatchedLvKey = 0;
static NSString *gEntranceMethodsSummary = nil;
static NSString *gEntrancePatchStatus = nil;
static UIImage *gCachedOfficialGradePNG = nil;
static NSInteger gCachedOfficialGradePNGLv = 0;
static __thread BOOL gDAILGInPayGradeHook = NO;
static __thread BOOL gDAILGInBadgeListHook = NO;
static NSString *gCachedMyUID = nil;
static NSString *gCachedMySecUID = nil;
static NSString *gCachedMyNick = nil;
static NSTimeInterval gCachedMyUIDTime = 0;
static uintptr_t gDidFireRealVipEnterForDispatcherAddr = 0;
static NSUInteger gJSONSelfPatchedCount = 0;
static NSUInteger gGPBSelfPatchedCount = 0;
static NSUInteger gLiveUserSelfMatchCount = 0;
static __thread BOOL tDAILGInJSONHook = NO;
static __thread BOOL tDAILGInGPBHook = NO;

static NSMutableDictionary<NSString *, id> *gGiftStructByID = nil; // giftIdStr -> HTSLiveGiftStruct
static NSMutableArray<NSDictionary *> *gCapturedRareGiftMeta = nil; // persisted/in-memory rare gift records
static NSMutableDictionary<NSString *, id> *gCapturedRareGiftStructs = nil;

static long long gSessionContribution = 0;
static NSUInteger gLocalGiftsSentCount = 0;
static NSUInteger gRealBillingBlockedCount = 0;
static NSString *gLastComboGiftID = nil;
static NSInteger gCurrentComboCount = 0;
static NSTimeInterval gLastComboTime = 0;
static uintptr_t gLastEnterBannerDispatcherAddr = 0;

static NSString * const kDAIRareGiftsPersistKey = @"dai_v103_live_rare_gifts";

static void DAILGInitCollectionsOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gGiftStructByID = [NSMutableDictionary dictionary];
        gCapturedRareGiftStructs = [NSMutableDictionary dictionary];
        gSeenLiveMsgClasses = [NSMutableSet set];
        NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kDAIRareGiftsPersistKey];
        gCapturedRareGiftMeta = [saved isKindOfClass:[NSArray class]] ? [saved mutableCopy] : [NSMutableArray array];
    });
}

static void DAILGLogHook(NSString *clsName, NSString *selName, BOOL ok, NSString *detail) {
    if (!gDAILiveGiftHookLogs) gDAILiveGiftHookLogs = [NSMutableArray array];
    [gDAILiveGiftHookLogs addObject:[NSString stringWithFormat:@"%@ %@.%@ %@", ok ? @"✅" : @"⚪", clsName, selName, detail ?: @""]];
}

static NSString *DAILGMethodDesc(Class cls, SEL sel) {
    if (!cls || !sel) return @"(类不存在)";
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return @"(方法不存在)";
    const char *enc = method_getTypeEncoding(m);
    return enc ? [NSString stringWithUTF8String:enc] : @"(未知签名)";
}

#pragma mark - Safe KVC & Formatting Helpers

static id DAILGKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static void DAILGSafeSet(id obj, NSString *key, id value) {
    if (!obj || key.length == 0 || !value) return;
    NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
    if (![obj respondsToSelector:NSSelectorFromString(setter)]) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {}
}

static NSString *DAILGStr(id v) {
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}

static long long DAILGLong(id v) {
    if ([v respondsToSelector:@selector(longLongValue)]) return [v longLongValue];
    return 0;
}

static NSString *DAILGFormatCommas(long long val) {
    NSNumberFormatter *nf = [[NSNumberFormatter alloc] init];
    nf.numberStyle = NSNumberFormatterDecimalStyle;
    nf.groupingSeparator = @",";
    return [nf stringFromNumber:@(MAX(0, val))] ?: [NSString stringWithFormat:@"%lld", MAX(0, val)];
}

static void DAILGShowLiveToast(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (!win) return;
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = msg;
        lbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        lbl.textColor = [DAITheme amberLightText];
        lbl.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.12 alpha:0.92];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.numberOfLines = 2;
        lbl.userInteractionEnabled = NO;
        lbl.layer.cornerRadius = 13.0;
        lbl.layer.masksToBounds = YES;
        lbl.layer.borderWidth = 0.9;
        lbl.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.75].CGColor;

        CGFloat maxW = MIN(win.bounds.size.width - 44.0, 320.0);
        CGSize sz = [lbl sizeThatFits:CGSizeMake(maxW - 24.0, 56.0)];
        CGFloat w = MIN(maxW, MAX(150.0, ceil(sz.width) + 24.0));
        CGFloat h = MAX(34.0, ceil(sz.height) + 14.0);
        CGFloat topY = win.safeAreaInsets.top + 52.0;
        lbl.frame = CGRectMake(floor((win.bounds.size.width - w) * 0.5), topY - 12.0, w, h);
        lbl.alpha = 0.0;
        [win addSubview:lbl];

        [UIView animateWithDuration:0.2 animations:^{
            lbl.alpha = 1.0;
            lbl.frame = CGRectMake(floor((win.bounds.size.width - w) * 0.5), topY, w, h);
        } completion:^(BOOL f) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.2 animations:^{ lbl.alpha = 0.0; } completion:^(BOOL f2) { [lbl removeFromSuperview]; }];
            });
        }];
    });
}

#pragma mark - Current Local User & Joker Synergy Builder

static id DAILGRealLoginUser(void) {
    NSArray<NSString *> *clsNames = @[@"AWEUserService", @"DYUserServiceImp", @"AWEAccountManager"];
    NSArray<NSString *> *singletons = @[@"sharedService", @"sharedInstance", @"defaultService", @"sharedManager"];
    for (NSString *cn in clsNames) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        for (NSString *ss in singletons) {
            SEL s = NSSelectorFromString(ss);
            if (![cls respondsToSelector:s]) continue;
            id inst = nil;
            @try { inst = ((id (*)(id, SEL))objc_msgSend)(cls, s); } @catch (NSException *e) {}
            if (!inst) continue;
            id u = DAILGKVC(inst, @"currentLoginUser") ?: DAILGKVC(inst, @"currentUser");
            if (u && DAILGStr(DAILGKVC(u, @"userID")).length > 0) return u;
        }
    }
    return nil;
}

static NSString *DAILGEffectiveDisplayNickname(void) {
    // Synergize with Joker Mode if active!
    if ([DAIJokerProfile isCurrentlyActive]) {
        NSString *js = [DAIJokerProfile activeTargetSummary];
        if (js.length > 0) {
            NSRange r = [js rangeOfString:@"（"];
            if (r.location != NSNotFound && r.location > 0) {
                return [js substringToIndex:r.location];
            }
            return js;
        }
    }
    id me = DAILGRealLoginUser();
    NSString *nick = DAILGStr(DAILGKVC(me, @"nickname"));
    return nick.length > 0 ? nick : @"神秘大佬";
}

static NSString *DAILGEffectiveAvatarURL(void) {
    id me = DAILGRealLoginUser();
    id av = DAILGKVC(me, @"avatarThumb") ?: DAILGKVC(me, @"avatarMedium") ?: DAILGKVC(me, @"avatarLarger");
    for (NSString *k in @[@"originURLList", @"URLList", @"urlList"]) {
        id list = DAILGKVC(av, k);
        if ([list isKindOfClass:[NSArray class]] && ((NSArray *)list).count > 0) {
            id first = ((NSArray *)list).firstObject;
            if ([first isKindOfClass:[NSString class]] && [(NSString *)first hasPrefix:@"http"]) {
                return (NSString *)first;
            }
        }
    }
    return @"";
}

static id DAILGBuildLiveImageWithURL(NSString *urlStr) {
    if (urlStr.length == 0) return nil;
    Class imgCls = NSClassFromString(@"HTSLiveImage");
    if (!imgCls) return nil;
    id img = nil;
    @try { img = [[imgCls alloc] init]; } @catch (NSException *e) { return nil; }
    if (!img) return nil;
    NSMutableArray *urls = [NSMutableArray arrayWithObject:urlStr];
    DAILGSafeSet(img, @"urlListArray", urls);
    DAILGSafeSet(img, @"URLListArray", urls);
    DAILGSafeSet(img, @"uri", urlStr);
    return img;
}

static id DAILGBuildLiveText(NSString *pattern, NSString * _Nullable fallbackText) {
    Class txtCls = NSClassFromString(@"HTSLiveText");
    if (!txtCls) return nil;
    id t = nil;
    @try { t = [[txtCls alloc] init]; } @catch (NSException *e) { return nil; }
    if (!t) return nil;
    DAILGSafeSet(t, @"defaultPattern", pattern ?: (fallbackText ?: @""));
    DAILGSafeSet(t, @"key", @"");
    return t;
}

static NSString *DAILGCachedMyUID(void) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (gCachedMyUID.length > 0 && (now - gCachedMyUIDTime) < 10.0) {
        return gCachedMyUID;
    }
    id me = DAILGRealLoginUser();
    NSString *uid = DAILGStr(DAILGKVC(me, @"userID"));
    NSString *sec = DAILGStr(DAILGKVC(me, @"secUserID"));
    NSString *nick = DAILGStr(DAILGKVC(me, @"nickname"));
    if (uid.length > 0) {
        gCachedMyUID = uid;
        if (sec.length > 0) gCachedMySecUID = sec;
        if (nick.length > 0) gCachedMyNick = nick;
        gCachedMyUIDTime = now;
    }
    return gCachedMyUID ?: @"";
}

static BOOL DAILGIsSelfLiveUser(id userObj) {
    if (!userObj) return NO;
    NSString *myUid = DAILGCachedMyUID();
    BOOL sawAnyUid = NO;
    if (myUid.length > 0) {
        for (NSString *k in @[@"id_p", @"idStr", @"userID", @"uid", @"userId"]) {
            NSString *v = DAILGStr(DAILGKVC(userObj, k));
            if (v.length > 0 && ![v isEqualToString:@"0"]) {
                sawAnyUid = YES;
                if ([v isEqualToString:myUid]) {
                    gLiveUserSelfMatchCount++;
                    return YES;
                }
            }
        }
    }
    if (gCachedMySecUID.length > 0) {
        for (NSString *sk in @[@"secUid", @"secUserID", @"sec_uid"]) {
            NSString *uSec = DAILGStr(DAILGKVC(userObj, sk));
            if (uSec.length > 0) {
                sawAnyUid = YES;
                if ([uSec isEqualToString:gCachedMySecUID]) {
                    gLiveUserSelfMatchCount++;
                    return YES;
                }
            }
        }
    }
    if (!sawAnyUid && gCachedMyNick.length > 0) {
        NSString *uNick = DAILGStr(DAILGKVC(userObj, @"nickname") ?: DAILGKVC(userObj, @"nickName"));
        if (uNick.length > 0 && [uNick isEqualToString:gCachedMyNick]) {
            gLiveUserSelfMatchCount++;
            return YES;
        }
    }
    return NO;
}

static Class DAILGResolvePayGradeClass(void) {
    return NSClassFromString(@"HTSLiveUser_PayGrade") ?: NSClassFromString(@"HTSLivePayGrade");
}

static void DAILGInspectPayGradeAndBadgeMetadataOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *pgImgProps = [NSMutableArray array];
        Class pgCls = DAILGResolvePayGradeClass();
        if (pgCls) {
            unsigned int pc = 0;
            objc_property_t *pl = class_copyPropertyList(pgCls, &pc);
            for (unsigned int i = 0; i < pc; i++) {
                const char *pn = property_getName(pl[i]);
                const char *pa = property_getAttributes(pl[i]);
                if (pn && pa && strstr(pa, "HTSLiveImage")) {
                    [pgImgProps addObject:[NSString stringWithUTF8String:pn]];
                }
            }
            if (pl) free(pl);
        }
        gPayGradeImagePropNames = [pgImgProps copy];

        NSMutableArray<NSString *> *ecImgProps = [NSMutableArray array];
        Class ecCls = NSClassFromString(@"HTSLiveMemberMessage_EffectConfig");
        if (ecCls) {
            unsigned int pc = 0;
            objc_property_t *pl = class_copyPropertyList(ecCls, &pc);
            for (unsigned int i = 0; i < pc; i++) {
                const char *pn = property_getName(pl[i]);
                const char *pa = property_getAttributes(pl[i]);
                if (pn && pa && strstr(pa, "HTSLiveImage")) {
                    [ecImgProps addObject:[NSString stringWithUTF8String:pn]];
                }
            }
            if (pl) free(pl);
        }
        gEffectConfigImagePropNames = [ecImgProps copy];

        NSMutableArray<NSString *> *uProps = [NSMutableArray array];
        Class uCls = NSClassFromString(@"HTSLiveUser");
        if (uCls) {
            unsigned int pc = 0;
            objc_property_t *pl = class_copyPropertyList(uCls, &pc);
            for (unsigned int i = 0; i < pc && uProps.count < 16; i++) {
                const char *pn = property_getName(pl[i]);
                if (!pn) continue;
                NSString *s = [NSString stringWithUTF8String:pn];
                NSString *low = s.lowercaseString;
                if ([low containsString:@"badge"] || [low containsString:@"grade"] || [low containsString:@"honor"] || [low containsString:@"wealth"]) {
                    [uProps addObject:s];
                }
            }
            if (pl) free(pl);
        }
        gUserBadgePropsSummary = [uProps componentsJoinedByString:@", "];

        // Inspect IESLivePayGradeEntranceViewModel & IESLivePrivilegeHonorLevelModel properties for diagnostics
        NSMutableArray<NSString *> *vmInfo = [NSMutableArray array];
        for (NSString *cn in @[@"IESLiveRevenueImpl.IESLivePayGradeEntranceViewModel", @"IESLivePrivilegeHonorLevelModel", @"HTSLivePayGradeResponse_Data"]) {
            Class c = NSClassFromString(cn);
            if (!c) continue;
            NSMutableArray<NSString *> *ps = [NSMutableArray array];
            unsigned int pc = 0;
            objc_property_t *pl = class_copyPropertyList(c, &pc);
            for (unsigned int i = 0; i < pc && ps.count < 12; i++) {
                const char *pn = property_getName(pl[i]);
                if (pn) [ps addObject:[NSString stringWithUTF8String:pn]];
            }
            if (pl) free(pl);
            if (ps.count > 0) {
                [vmInfo addObject:[NSString stringWithFormat:@"%@(%@)", cn, [ps componentsJoinedByString:@","]]];
            }
        }
        if (vmInfo.count > 0) {
            gEntranceVMPropsSummary = [vmInfo componentsJoinedByString:@" | "];
        }
    });
}

static NSString *DAILGFirstURLFromLiveImage(id imgObj) {
    if (!imgObj) return @"";
    id arr = DAILGKVC(imgObj, @"urlListArray") ?: DAILGKVC(imgObj, @"URLListArray") ?: DAILGKVC(imgObj, @"urlList") ?: DAILGKVC(imgObj, @"urls");
    if ([arr isKindOfClass:[NSArray class]] && ((NSArray *)arr).count > 0 && [((NSArray *)arr).firstObject isKindOfClass:[NSString class]]) {
        return (NSString *)((NSArray *)arr).firstObject;
    }
    return @"";
}

static BOOL DAILGIsWealthBadgeImage(id imgObj) {
    if (!imgObj) return NO;
    NSInteger itype = (NSInteger)DAILGLong(DAILGKVC(imgObj, @"imageType"));
    if (itype == 1) return YES;
    NSString *u = DAILGFirstURLFromLiveImage(imgObj).lowercaseString;
    if ([u containsString:@"grade_level"] || [u containsString:@"user_grade"] || [u containsString:@"pay_grade"] || [u containsString:@"honor_level"]) {
        return YES;
    }
    NSString *uri = DAILGStr(DAILGKVC(imgObj, @"uri")).lowercaseString;
    if ([uri containsString:@"grade_level"] || [uri containsString:@"user_grade"] || [uri containsString:@"pay_grade"]) {
        return YES;
    }
    return NO;
}

static NSString *DAILGRewriteGradeURLString(NSString *u, NSInteger oldLv, NSInteger newLv) {
    if (u.length == 0 || newLv <= 0) return u ?: @"";
    NSString *res = u;
    // Universal regex for official Douyin 40.6.0 CDN URLs: e.g. new_user_grade_level_v1_33.png -> new_user_grade_level_v1_75.png
    static NSRegularExpression *gradeRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gradeRegex = [NSRegularExpression regularExpressionWithPattern:@"((?:grade|level)_v[0-9]+_)[0-9]+(\\.png)" options:NSRegularExpressionCaseInsensitive error:nil];
    });
    if (gradeRegex) {
        NSString *repl = [NSString stringWithFormat:@"$1%ld$2", (long)newLv];
        NSString *r = [gradeRegex stringByReplacingMatchesInString:res options:0 range:NSMakeRange(0, res.length) withTemplate:repl];
        if (r.length > 0 && ![r isEqualToString:res]) {
            return r;
        }
    }
    if (oldLv > 0 && oldLv != newLv) {
        NSString *oldStr = [NSString stringWithFormat:@"%ld", (long)oldLv];
        NSString *newStr = [NSString stringWithFormat:@"%ld", (long)newLv];
        NSArray<NSString *> *patterns = @[
            [NSString stringWithFormat:@"_%@.", oldStr],
            [NSString stringWithFormat:@"_%@_", oldStr],
            [NSString stringWithFormat:@"_%@~", oldStr],
            [NSString stringWithFormat:@"level_%@", oldStr],
            [NSString stringWithFormat:@"grade_%@", oldStr]
        ];
        NSArray<NSString *> *repls = @[
            [NSString stringWithFormat:@"_%@.", newStr],
            [NSString stringWithFormat:@"_%@_", newStr],
            [NSString stringWithFormat:@"_%@~", newStr],
            [NSString stringWithFormat:@"level_%@", newStr],
            [NSString stringWithFormat:@"grade_%@", newStr]
        ];
        for (NSUInteger p = 0; p < patterns.count; p++) {
            if ([res containsString:patterns[p]]) {
                return [res stringByReplacingOccurrencesOfString:patterns[p] withString:repls[p]];
            }
        }
    }
    return res;
}

static void DAILGPatchImageURLsForLevel(id imgObj, NSInteger oldLv, NSInteger newLv) {
    if (!imgObj || newLv <= 0) return;
    // Patch HTSLiveImage_Content (dynamic level text rendered over badge shield!)
    id content = DAILGKVC(imgObj, @"content");
    if (content && [content respondsToSelector:@selector(copyWithZone:)]) {
        @try {
            id cCopy = [content copy];
            DAILGSafeSet(cCopy, @"level", @(newLv));
            DAILGSafeSet(cCopy, @"name", [NSString stringWithFormat:@"%ld", (long)newLv]);
            DAILGSafeSet(cCopy, @"alternativeText", [NSString stringWithFormat:@"荣誉等级%ld级", (long)newLv]);
            DAILGSafeSet(imgObj, @"content", cCopy);
        } @catch (NSException *e) {}
    }

    // Rewrite uri field too
    NSString *uri = DAILGStr(DAILGKVC(imgObj, @"uri"));
    if (uri.length > 0) {
        NSString *newUri = DAILGRewriteGradeURLString(uri, oldLv, newLv);
        if (![newUri isEqualToString:uri]) {
            DAILGSafeSet(imgObj, @"uri", newUri);
        }
    }

    // Handle BOTH NSMutableArray and immutable NSArray across all URL array keys!
    for (NSString *uk in @[@"urlListArray", @"URLListArray", @"urlList", @"urls"]) {
        id arr = DAILGKVC(imgObj, uk);
        if (![arr isKindOfClass:[NSArray class]] || ((NSArray *)arr).count == 0) continue;
        NSMutableArray *mut = [arr isKindOfClass:[NSMutableArray class]] ? (NSMutableArray *)arr : [(NSArray *)arr mutableCopy];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < mut.count; i++) {
            id item = mut[i];
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *origU = (NSString *)item;
            NSString *patchedU = DAILGRewriteGradeURLString(origU, oldLv, newLv);
            if (![patchedU isEqualToString:origU]) {
                mut[i] = patchedU;
                changed = YES;
            }
        }
        if (changed && ![arr isKindOfClass:[NSMutableArray class]]) {
            DAILGSafeSet(imgObj, uk, mut);
        }
    }
}

static id DAILGBuildWealthBadgeImageForLevel(NSInteger lv) {
    if (lv < 1) lv = 1;
    if (lv > 75) lv = 75;
    os_unfair_lock_lock(&gDAILiveGiftLock);
    id tplImg = gHarvestedWealthBadgeImage;
    NSInteger tplLv = gHarvestedWealthBadgeLevel;
    os_unfair_lock_unlock(&gDAILiveGiftLock);

    if (tplImg && [tplImg respondsToSelector:@selector(copyWithZone:)]) {
        id imgCopy = nil;
        @try { imgCopy = [tplImg copy]; } @catch (NSException *e) { imgCopy = nil; }
        if (imgCopy) {
            DAILGPatchImageURLsForLevel(imgCopy, tplLv, lv);
            DAILGSafeSet(imgCopy, @"imageType", @(1));
            return imgCopy;
        }
    }

    // Verified 40.6.0 official Douyin webcast wealth badge CDN URLs (works immediately from second 0!)
    Class imgCls = NSClassFromString(@"HTSLiveImage");
    if (!imgCls) return nil;
    id img = nil;
    @try { img = [[imgCls alloc] init]; } @catch (NSException *e) { return nil; }
    if (!img) return nil;

    NSString *u1 = [NSString stringWithFormat:@"https://p3-webcast.douyinpic.com/img/webcast/new_user_grade_level_v1_%ld.png~tplv-obj.image", (long)lv];
    NSString *u2 = [NSString stringWithFormat:@"https://p6-webcast.douyinpic.com/img/webcast/new_user_grade_level_v1_%ld.png~tplv-obj.image", (long)lv];
    NSString *u3 = [NSString stringWithFormat:@"https://p9-webcast.douyinpic.com/img/webcast/new_user_grade_level_v1_%ld.png~tplv-obj.image", (long)lv];
    NSMutableArray *urls = [NSMutableArray arrayWithObjects:u1, u2, u3, nil];
    DAILGSafeSet(img, @"urlListArray", urls);
    DAILGSafeSet(img, @"URLListArray", urls);
    DAILGSafeSet(img, @"uri", [NSString stringWithFormat:@"webcast/new_user_grade_level_v1_%ld.png", (long)lv]);
    DAILGSafeSet(img, @"imageType", @(1));
    DAILGSafeSet(img, @"width", @(36));
    DAILGSafeSet(img, @"height", @(16));
    DAILGSafeSet(img, @"avgColor", @"#F59E0B");

    Class contentCls = NSClassFromString(@"HTSLiveImage_Content");
    if (contentCls) {
        id content = nil;
        @try { content = [[contentCls alloc] init]; } @catch (NSException *e) {}
        if (content) {
            DAILGSafeSet(content, @"name", [NSString stringWithFormat:@"%ld", (long)lv]);
            DAILGSafeSet(content, @"fontColor", @"#FFFFFF");
            DAILGSafeSet(content, @"level", @(lv));
            DAILGSafeSet(content, @"alternativeText", [NSString stringWithFormat:@"荣誉等级%ld级", (long)lv]);
            DAILGSafeSet(img, @"content", content);
        }
    }
    return img;
}

static void DAILGFetchOfficialGradePNGForLevel(NSInteger lv, void (^completion)(UIImage * _Nullable img)) {
    if (lv < 1) lv = 1;
    if (lv > 75) lv = 75;
    if (gCachedOfficialGradePNG && gCachedOfficialGradePNGLv == lv) {
        if (completion) completion(gCachedOfficialGradePNG);
        return;
    }
    NSString *urlStr = [NSString stringWithFormat:@"https://p3-webcast.douyinpic.com/img/webcast/new_user_grade_level_v1_%ld.png~tplv-obj.image", (long)lv];
    NSURL *u = [NSURL URLWithString:urlStr];
    if (!u) { if (completion) completion(nil); return; }
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.protocolClasses = @[];
    cfg.timeoutIntervalForRequest = 8.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    [[sess dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        [sess finishTasksAndInvalidate];
        UIImage *img = (data.length > 0) ? [UIImage imageWithData:data scale:[UIScreen mainScreen].scale] : nil;
        if (!img && data.length > 0) img = [UIImage imageWithData:data];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (img) {
                gCachedOfficialGradePNG = img;
                gCachedOfficialGradePNGLv = lv;
            }
            if (completion) completion(img);
        });
    }] resume];
}

static BOOL DAILGApplyOfficialGradeImageToViewTree(UIView *rootView, UIImage *gradeImg, NSInteger lv, NSInteger depth) {
    if (!rootView || !gradeImg || depth > 8) return NO;
    BOOL applied = NO;
    if ([rootView isKindOfClass:[UIImageView class]]) {
        UIImageView *iv = (UIImageView *)rootView;
        CGSize sz = iv.bounds.size;
        if (sz.width >= 14.0 && sz.width <= 90.0 && sz.height >= 10.0 && sz.height <= 46.0) {
            iv.image = gradeImg;
            iv.contentMode = UIViewContentModeScaleAspectFit;
            applied = YES;
        }
    } else if ([rootView isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)rootView;
        if ([btn imageForState:UIControlStateNormal]) {
            [btn setImage:gradeImg forState:UIControlStateNormal];
            applied = YES;
        }
    } else if ([rootView isKindOfClass:[UILabel class]]) {
        UILabel *lbl = (UILabel *)rootView;
        NSString *t = [lbl.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length >= 1 && t.length <= 6) {
            if ([t hasPrefix:@"Lv."] || [t hasPrefix:@"LV."]) {
                lbl.text = [NSString stringWithFormat:@"Lv.%ld", (long)lv];
                applied = YES;
            } else {
                NSInteger n = [t integerValue];
                if (n >= 1 && n <= 75 && [t isEqualToString:[NSString stringWithFormat:@"%ld", (long)n]]) {
                    lbl.text = [NSString stringWithFormat:@"%ld", (long)lv];
                    applied = YES;
                }
            }
        }
    }
    for (UIView *sub in rootView.subviews) {
        if (DAILGApplyOfficialGradeImageToViewTree(sub, gradeImg, lv, depth + 1)) applied = YES;
    }
    return applied;
}

static void DAILGCollectEntranceViewsFromWindow(UIView *v, NSMutableArray<UIView *> *outViews, NSInteger depth) {
    if (!v || depth > 14 || outViews.count >= 6) return;
    const char *cn = object_getClassName(v);
    if (cn && (strstr(cn, "PayGradeEntrance") != NULL || strstr(cn, "GradeEntrance") != NULL || strstr(cn, "HonorLevelEntrance") != NULL)) {
        [outViews addObject:v];
        return;
    }
    for (UIView *sub in v.subviews) {
        DAILGCollectEntranceViewsFromWindow(sub, outViews, depth + 1);
    }
}

static void DAILGPatchPayGradeEntranceControllerUI(id controllerObj) {
    if (!controllerObj || ![DAILiveLocalGift isCurrentlyActive]) return;
    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
    DAILGFetchOfficialGradePNGForLevel(lv, ^(UIImage * _Nullable gradeImg) {
        if (!gradeImg || ![DAILiveLocalGift isCurrentlyActive]) return;
        NSMutableArray<UIView *> *candidateViews = [NSMutableArray array];
        if ([controllerObj isKindOfClass:[UIView class]]) {
            [candidateViews addObject:(UIView *)controllerObj];
        } else if ([controllerObj isKindOfClass:[UIViewController class]] && [(UIViewController *)controllerObj isViewLoaded]) {
            [candidateViews addObject:((UIViewController *)controllerObj).view];
        }
        // Scan object ivars on controllerObj for any UIView / toolbar item holding a UIView
        unsigned int ic = 0;
        Ivar *ivars = class_copyIvarList([controllerObj class], &ic);
        NSMutableArray<NSString *> *ivarNames = [NSMutableArray array];
        for (unsigned int i = 0; i < ic; i++) {
            const char *inm = ivar_getName(ivars[i]);
            const char *ityp = ivar_getTypeEncoding(ivars[i]);
            if (inm && ivarNames.count < 10) [ivarNames addObject:[NSString stringWithUTF8String:inm]];
            if (!ityp || ityp[0] != '@') continue;
            id val = nil;
            @try { val = object_getIvar(controllerObj, ivars[i]); } @catch (NSException *e) { val = nil; }
            if (!val) continue;
            if ([val isKindOfClass:[UIView class]]) {
                [candidateViews addObject:(UIView *)val];
            } else {
                for (NSString *vk in @[@"view", @"customView", @"contentView", @"entranceView", @"iconImageView", @"badgeView", @"button"]) {
                    id sv = DAILGKVC(val, vk);
                    if ([sv isKindOfClass:[UIView class]]) {
                        [candidateViews addObject:(UIView *)sv];
                    }
                }
            }
        }
        if (ivars) free(ivars);

        // Also scan active keyWindow for PayGradeEntrance view classes
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (win) DAILGCollectEntranceViewsFromWindow(win, candidateViews, 0);

        NSUInteger hitCount = 0;
        for (UIView *cv in candidateViews) {
            if (DAILGApplyOfficialGradeImageToViewTree(cv, gradeImg, lv, 0)) hitCount++;
        }
        gEntrancePatchStatus = [NSString stringWithFormat:@"views=%lu, hit=%lu, ivars=[%@]",
                                (unsigned long)candidateViews.count, (unsigned long)hitCount,
                                [ivarNames componentsJoinedByString:@","]];
    });
}

static NSMutableArray *DAILGInjectWealthBadgeIntoArray(id _Nullable existingArr, NSInteger lv) {
    // STRICT IN-PLACE PATCH ONLY: never detach or synthesize extra elements into live chat badge arrays!
    if ([existingArr isKindOfClass:[NSMutableArray class]]) {
        NSMutableArray *mut = (NSMutableArray *)existingArr;
        NSNumber *doneLv = objc_getAssociatedObject(mut, &kDAIAssocPatchedLvKey);
        if (doneLv && doneLv.integerValue == lv) return mut;
        for (NSUInteger i = 0; i < mut.count; i++) {
            id item = mut[i];
            if (DAILGIsWealthBadgeImage(item)) {
                DAILGPatchImageURLsForLevel(item, 0, lv);
            }
        }
        objc_setAssociatedObject(mut, &kDAIAssocPatchedLvKey, @(lv), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return mut;
    }

    NSMutableArray *mut = [existingArr isKindOfClass:[NSArray class]] ? [(NSArray *)existingArr mutableCopy] : [NSMutableArray array];
    BOOL patchedExisting = NO;
    for (NSUInteger i = 0; i < mut.count; i++) {
        id item = mut[i];
        if (DAILGIsWealthBadgeImage(item)) {
            DAILGPatchImageURLsForLevel(item, 0, lv);
            patchedExisting = YES;
        }
    }
    if (!patchedExisting && existingArr == nil) {
        id badgeImg = DAILGBuildWealthBadgeImageForLevel(lv);
        if (badgeImg) [mut insertObject:badgeImg atIndex:0];
    }
    return mut;
}

static void DAILGPatchArbitraryBadgeObjInPlace(id obj, NSInteger lv, NSInteger depth) {
    if (!obj || depth > 3) return;
    Class imgCls = NSClassFromString(@"HTSLiveImage");
    if (imgCls && [obj isKindOfClass:imgCls]) {
        if (DAILGIsWealthBadgeImage(obj)) {
            DAILGPatchImageURLsForLevel(obj, 0, lv);
        }
        return;
    }
    unsigned int pc = 0;
    objc_property_t *pl = class_copyPropertyList([obj class], &pc);
    if (!pl) return;
    NSMutableArray<NSString *> *capturedNames = (!gDSLBadgePropsSummary && depth == 0) ? [NSMutableArray array] : nil;
    for (unsigned int i = 0; i < pc; i++) {
        const char *pn = property_getName(pl[i]);
        if (!pn) continue;
        NSString *key = [NSString stringWithUTF8String:pn];
        if (capturedNames && capturedNames.count < 14) [capturedNames addObject:key];
        if ([key hasSuffix:@"_Count"] || [key hasPrefix:@"has"]) continue;
        id val = DAILGKVC(obj, key);
        if (!val) continue;
        if (imgCls && [val isKindOfClass:imgCls]) {
            if (DAILGIsWealthBadgeImage(val)) {
                DAILGPatchImageURLsForLevel(val, 0, lv);
            }
        } else if ([val isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)val;
            if ([s containsString:@"grade_level"] || [s containsString:@"user_grade"] || [s containsString:@"pay_grade"]) {
                NSString *rw = DAILGRewriteGradeURLString(s, 0, lv);
                if (![rw isEqualToString:s]) DAILGSafeSet(obj, key, rw);
            }
        } else if ([val isKindOfClass:[NSArray class]]) {
            for (id sub in (NSArray *)val) {
                DAILGPatchArbitraryBadgeObjInPlace(sub, lv, depth + 1);
            }
        } else {
            const char *vcn = object_getClassName(val);
            if (vcn && (strncmp(vcn, "HTSLive", 7) == 0 || strncmp(vcn, "IESLive", 7) == 0)) {
                DAILGPatchArbitraryBadgeObjInPlace(val, lv, depth + 1);
            }
        }
    }
    free(pl);
    if (capturedNames.count > 0) {
        gDSLBadgePropsSummary = [NSString stringWithFormat:@"%@(%@)", NSStringFromClass([obj class]), [capturedNames componentsJoinedByString:@","]];
    }
}

static id DAILGPatchPublicAreaBadgeInfo(id _Nullable rawInfo, NSInteger lv) {
    if (!rawInfo) return nil;
    // Patch IN-PLACE once per lv so we NEVER return a detached copy that breaks chat bubble identity/caching!
    NSNumber *doneLv = objc_getAssociatedObject(rawInfo, &kDAIAssocPatchedLvKey);
    if (doneLv && doneLv.integerValue == lv) return rawInfo;
    id info = rawInfo;

    if (!gPublicAreaBadgePropNames) {
        NSMutableArray<NSString *> *ps = [NSMutableArray array];
        unsigned int pc = 0;
        objc_property_t *pl = class_copyPropertyList([info class], &pc);
        for (unsigned int i = 0; i < pc; i++) {
            const char *pn = property_getName(pl[i]);
            if (pn) [ps addObject:[NSString stringWithUTF8String:pn]];
        }
        if (pl) free(pl);
        gPublicAreaBadgePropNames = [ps copy];
    }

    Class imgCls = NSClassFromString(@"HTSLiveImage");
    for (NSString *pn in gPublicAreaBadgePropNames) {
        if ([pn hasSuffix:@"_Count"] || [pn hasPrefix:@"has"]) continue;
        id val = DAILGKVC(info, pn);
        if (!val) continue;
        if (imgCls && [val isKindOfClass:imgCls]) {
            if (DAILGIsWealthBadgeImage(val)) {
                DAILGPatchImageURLsForLevel(val, 0, lv);
            }
        } else if ([val isKindOfClass:[NSArray class]]) {
            // Handles BOTH HTSLiveImage arrays AND webcastDslBadgeListArray (DSL badges)!
            for (id elem in (NSArray *)val) {
                DAILGPatchArbitraryBadgeObjInPlace(elem, lv, 0);
            }
        } else if ([val isKindOfClass:[NSDictionary class]]) {
            for (id k in [(NSDictionary *)val allKeys]) {
                id v = ((NSDictionary *)val)[k];
                if (v) DAILGPatchArbitraryBadgeObjInPlace(v, lv, 0);
            }
        } else if ([val respondsToSelector:NSSelectorFromString(@"enumerateKeysAndObjectsUsingBlock:")]) {
            NSString *vCls = NSStringFromClass([val class]);
            if (!gBadgeMapClassName) gBadgeMapClassName = vCls;
            // Mutate existing HTSLiveImage values IN-PLACE (zero key-type mismatch across Int32/Int64/UInt32 GPB dicts!)
            @try {
                SEL enumSel = NSSelectorFromString(@"enumerateKeysAndObjectsUsingBlock:");
                if ([vCls containsString:@"Int32"] || [vCls containsString:@"UInt32"]) {
                    void (^blk32)(int32_t, id, BOOL *) = ^(int32_t k, id obj, BOOL *stop) {
                        if (obj) DAILGPatchArbitraryBadgeObjInPlace(obj, lv, 0);
                    };
                    ((void (*)(id, SEL, id))objc_msgSend)(val, enumSel, blk32);
                } else if ([vCls containsString:@"Int64"] || [vCls containsString:@"UInt64"]) {
                    void (^blk64)(int64_t, id, BOOL *) = ^(int64_t k, id obj, BOOL *stop) {
                        if (obj) DAILGPatchArbitraryBadgeObjInPlace(obj, lv, 0);
                    };
                    ((void (*)(id, SEL, id))objc_msgSend)(val, enumSel, blk64);
                }
            } @catch (NSException *e) {}
        }
    }
    objc_setAssociatedObject(info, &kDAIAssocPatchedLvKey, @(lv), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return info;
}

static id DAILGBuildCustomPayGradeFromBase(id _Nullable basePG) {
    DAILGInspectPayGradeAndBadgeMetadataOnce();
    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
    id pg = nil;
    os_unfair_lock_lock(&gDAILiveGiftLock);
    id harvested = gHarvestedHighPayGrade;
    NSInteger harvestedLv = gHarvestedHighPayGradeLevel;
    os_unfair_lock_unlock(&gDAILiveGiftLock);

    id source = basePG ?: harvested;
    NSInteger srcLv = (source == harvested) ? harvestedLv : (NSInteger)DAILGLong(DAILGKVC(source, @"level"));
    if (source && [source respondsToSelector:@selector(copyWithZone:)]) {
        @try { pg = [source copy]; } @catch (NSException *e) { pg = nil; }
    }
    if (!pg) {
        Class pgCls = DAILGResolvePayGradeClass();
        if (pgCls) {
            @try { pg = [[pgCls alloc] init]; } @catch (NSException *e) {}
        }
    }
    if (pg) {
        id fallbackBadge = DAILGBuildWealthBadgeImageForLevel(lv);
        // ONLY rewrite real level-icon fields (never touch diamondIcon / nextIcon / recentConsumeBadge / gradeBanner!)
        for (NSString *ik in @[@"newImIconWithLevel", @"imIconWithLevel", @"newLiveIcon", @"liveIcon", @"icon"]) {
            id imgObj = DAILGKVC(pg, ik);
            if (imgObj && [imgObj respondsToSelector:@selector(copyWithZone:)]) {
                @try {
                    id imgCopy = [imgObj copy];
                    DAILGPatchImageURLsForLevel(imgCopy, srcLv, lv);
                    DAILGSafeSet(pg, ik, imgCopy);
                } @catch (NSException *e) {}
            } else if (fallbackBadge && ([ik isEqualToString:@"newImIconWithLevel"] || [ik isEqualToString:@"newLiveIcon"])) {
                DAILGSafeSet(pg, ik, [fallbackBadge copy]);
            }
        }
        // Also patch gradeIconListArray (HTSLiveUser_PayGrade_GradeIcon) if present
        id giList = DAILGKVC(pg, @"gradeIconListArray");
        if ([giList isKindOfClass:[NSArray class]]) {
            for (id gi in (NSArray *)giList) {
                id iconObj = DAILGKVC(gi, @"icon");
                if (iconObj) DAILGPatchImageURLsForLevel(iconObj, srcLv, lv);
                DAILGSafeSet(gi, @"level", @(lv));
            }
        }
        long long scoreVal = MAX(100000LL, (long long)lv * 100000LL);
        DAILGSafeSet(pg, @"level", @(lv));
        DAILGSafeSet(pg, @"gradeLevel", @(lv));
        DAILGSafeSet(pg, @"score", @(scoreVal));
        DAILGSafeSet(pg, @"totalDiamondCount", @(scoreVal));
        DAILGSafeSet(pg, @"thisGradeMinDiamond", @(MAX(0LL, (long long)(lv - 1) * 100000LL)));
        DAILGSafeSet(pg, @"thisGradeMaxDiamond", @((long long)(lv + 1) * 100000LL));
        DAILGSafeSet(pg, @"nextDiamond", @((long long)(lv + 1) * 100000LL));
        DAILGSafeSet(pg, @"gradeDescribe", [NSString stringWithFormat:@"%ld级", (long)lv]);
    }
    return pg;
}

static id DAILGBuildCustomPayGrade(void) {
    return DAILGBuildCustomPayGradeFromBase(nil);
}

static void DAILGHarvestBadgesFromNonSelfUser(id userObj) {
    if (!userObj) return;
    // 1. Harvest wealth badge HTSLiveImage from badgeImageListV2Array / badgeImageListArray
    for (NSString *bk in @[@"badgeImageListV2Array", @"badgeImageListArray"]) {
        id arr = DAILGKVC(userObj, bk);
        if (![arr isKindOfClass:[NSArray class]]) continue;
        for (id img in (NSArray *)arr) {
            NSInteger itype = (NSInteger)DAILGLong(DAILGKVC(img, @"imageType"));
            id content = DAILGKVC(img, @"content");
            NSInteger clv = (NSInteger)DAILGLong(DAILGKVC(content, @"level"));
            NSString *u = DAILGFirstURLFromLiveImage(img);
            NSString *ulow = u.lowercaseString;
            BOOL looksWealth = (itype == 1 || clv >= 1 || [ulow containsString:@"grade"] || [ulow containsString:@"level"]);
            if (looksWealth && u.length > 0) {
                NSInteger effectiveLv = clv;
                if (effectiveLv <= 0) {
                    id pg = DAILGKVC(userObj, @"payGrade");
                    effectiveLv = (NSInteger)DAILGLong(DAILGKVC(pg, @"level"));
                }
                if (effectiveLv < 1) effectiveLv = 1;
                os_unfair_lock_lock(&gDAILiveGiftLock);
                if (!gHarvestedWealthBadgeImage || effectiveLv >= gHarvestedWealthBadgeLevel) {
                    gHarvestedWealthBadgeImage = img;
                    gHarvestedWealthBadgeLevel = effectiveLv;
                    gHarvestedPayGradeIconURLSample = u;
                }
                os_unfair_lock_unlock(&gDAILiveGiftLock);
                break;
            }
        }
    }

    // 2. Harvest real HTSLiveUser_PayGrade from ANY non-self user with level >= 1
    id pg = DAILGKVC(userObj, @"payGrade");
    NSInteger lv = (NSInteger)DAILGLong(DAILGKVC(pg, @"level"));
    if (pg && lv >= 1) {
        os_unfair_lock_lock(&gDAILiveGiftLock);
        if (!gHarvestedHighPayGrade || lv >= gHarvestedHighPayGradeLevel) {
            gHarvestedHighPayGrade = pg;
            gHarvestedHighPayGradeLevel = lv;
            if (gHarvestedPayGradeIconURLSample.length == 0) {
                DAILGInspectPayGradeAndBadgeMetadataOnce();
                for (NSString *ik in gPayGradeImagePropNames) {
                    NSString *u = DAILGFirstURLFromLiveImage(DAILGKVC(pg, ik));
                    if (u.length > 0) { gHarvestedPayGradeIconURLSample = u; break; }
                }
            }
        }
        os_unfair_lock_unlock(&gDAILiveGiftLock);
    }
}

static void DAILGPatchSelfUserInPlace(id userObj) {
    if (!userObj || ![DAILiveLocalGift isCurrentlyActive]) return;
    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
    gDAILGInPayGradeHook = YES;
    id curPG = DAILGKVC(userObj, @"payGrade");
    id customPG = DAILGBuildCustomPayGradeFromBase(curPG);
    gDAILGInPayGradeHook = NO;
    if (customPG) DAILGSafeSet(userObj, @"payGrade", customPG);
    DAILGSafeSet(userObj, @"level", @(lv));

    gDAILGInBadgeListHook = YES;
    for (NSString *bk in @[@"badgeImageListArray", @"badgeImageListV2Array"]) {
        id curArr = DAILGKVC(userObj, bk);
        if (curArr) {
            NSMutableArray *patched = DAILGInjectWealthBadgeIntoArray(curArr, lv);
            if (patched && patched != curArr) DAILGSafeSet(userObj, bk, patched);
        }
    }
    gDAILGInBadgeListHook = NO;

    gDAILGInPublicBadgeHook = YES;
    id rawPub = DAILGKVC(userObj, @"publicAreaBadgeInfo");
    if (rawPub) {
        (void)DAILGPatchPublicAreaBadgeInfo(rawPub, lv);
    }
    gDAILGInPublicBadgeHook = NO;
}

/// Build an HTSLiveUser representing the local user (or Joker target).
/// When `avoidSelfDedupe == YES`, uses a synthetic non-self id_p so Douyin's IM Gift/Member subscribers
/// NEVER silently filter it out as a duplicate self-echo (still shows exact nickname, avatar & Lv.xx badge!).
static id DAILGBuildFakeHTSLiveUserAvoidingSelfDedupe(BOOL avoidSelfDedupe) {
    Class userCls = NSClassFromString(@"HTSLiveUser");
    if (!userCls) return nil;
    id u = nil;
    @try { u = [[userCls alloc] init]; } @catch (NSException *e) { return nil; }
    if (!u) return nil;

    id realMe = DAILGRealLoginUser();
    NSString *uidStr = DAILGStr(DAILGKVC(realMe, @"userID"));
    NSString *secStr = DAILGStr(DAILGKVC(realMe, @"secUserID"));
    NSString *nick = DAILGEffectiveDisplayNickname();
    NSString *avUrl = DAILGEffectiveAvatarURL();
    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;

    long long uidNum = [uidStr longLongValue];
    long long effectiveUidNum = uidNum;
    if (avoidSelfDedupe) {
        effectiveUidNum = (uidNum > 10000LL) ? (uidNum - 1LL) : 9876543210LL;
    }
    if (effectiveUidNum > 0) {
        NSString *effUidStr = [NSString stringWithFormat:@"%lld", effectiveUidNum];
        DAILGSafeSet(u, @"id_p", @(effectiveUidNum));
        DAILGSafeSet(u, @"userID", effUidStr);
        DAILGSafeSet(u, @"shortId", @(effectiveUidNum));
    }
    if (secStr.length > 0 && !avoidSelfDedupe) {
        DAILGSafeSet(u, @"secUid", secStr);
        DAILGSafeSet(u, @"secUserID", secStr);
    }
    DAILGSafeSet(u, @"nickname", nick);
    DAILGSafeSet(u, @"nickName", nick);
    DAILGSafeSet(u, @"displayId", nick);
    DAILGSafeSet(u, @"level", @(lv));

    id liveImg = DAILGBuildLiveImageWithURL(avUrl);
    if (liveImg) {
        DAILGSafeSet(u, @"avatarThumb", liveImg);
        DAILGSafeSet(u, @"avatarMedium", liveImg);
        DAILGSafeSet(u, @"avatarLarge", liveImg);
    }

    id pg = DAILGBuildCustomPayGrade();
    if (pg) {
        DAILGSafeSet(u, @"payGrade", pg);
    }
    NSMutableArray *badges = DAILGInjectWealthBadgeIntoArray(nil, lv);
    if (badges.count > 0) {
        DAILGSafeSet(u, @"badgeImageListArray", badges);
        DAILGSafeSet(u, @"badgeImageListV2Array", [badges mutableCopy]);
    }
    return u;
}

static id DAILGBuildFakeHTSLiveUser(void) {
    return DAILGBuildFakeHTSLiveUserAvoidingSelfDedupe(NO);
}

static id DAILGUnwrapGiftStruct(id rawGift) {
    if (!rawGift) return nil;
    Class structCls = NSClassFromString(@"HTSLiveGiftStruct");
    if (structCls && [rawGift isKindOfClass:structCls]) return rawGift;
    for (NSString *k in @[@"gift", @"giftStruct", @"giftModel", @"model", @"realGift", @"originGift"]) {
        id sub = DAILGKVC(rawGift, k);
        if (sub && (!structCls || [sub isKindOfClass:structCls])) return sub;
    }
    return rawGift;
}

static NSString *DAILGFormatRankScoreStr(long long score) {
    if (score >= 10000LL) {
        return [NSString stringWithFormat:@"%.1f万", (double)score / 10000.0];
    }
    return [NSString stringWithFormat:@"%lld", MAX(0LL, score)];
}

static void DAILGInjectSelfIntoRoomUserSeqMessage(id seqMsg) {
    if (!seqMsg || ![DAILiveLocalGift isCurrentlyActive] || ![DAIConfig shared].liveLocalSyncRankEnabled || gSessionContribution <= 0) return;
    id ranks = DAILGKVC(seqMsg, @"ranksArray") ?: DAILGKVC(seqMsg, @"seatsArray");
    if (![ranks isKindOfClass:[NSMutableArray class]] || ((NSMutableArray *)ranks).count == 0) return;
    NSMutableArray *arr = (NSMutableArray *)ranks;
    id first = arr.firstObject;
    if (!first || ![first respondsToSelector:@selector(copyWithZone:)]) return;
    id myEntry = nil;
    @try { myEntry = [first copy]; } @catch (NSException *e) { return; }
    if (!myEntry) return;

    id fakeU = DAILGBuildFakeHTSLiveUser();
    if (fakeU) DAILGSafeSet(myEntry, @"user", fakeU);
    DAILGSafeSet(myEntry, @"score", @(gSessionContribution));
    DAILGSafeSet(myEntry, @"scoreStr", DAILGFormatRankScoreStr(gSessionContribution));
    DAILGSafeSet(myEntry, @"rank", @(1));

    NSString *myUid = DAILGCachedMyUID();
    NSMutableIndexSet *dups = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < arr.count; i++) {
        id eu = DAILGKVC(arr[i], @"user");
        NSString *euid = DAILGStr(DAILGKVC(eu, @"id_p") ?: DAILGKVC(eu, @"userID"));
        if (myUid.length > 0 && [euid isEqualToString:myUid]) [dups addIndex:i];
    }
    if (dups.count > 0) [arr removeObjectsAtIndexes:dups];
    [arr insertObject:myEntry atIndex:0];
}

static id DAILGBuildFreshCommonWithMethod(NSString *methodName);

static void DAILGTriggerFakeRankUpdateNow(void) {
    id dispatcher = gActiveLiveDispatcher;
    if (!dispatcher || ![DAILiveLocalGift isCurrentlyActive] || ![DAIConfig shared].liveLocalSyncRankEnabled || gSessionContribution <= 0) return;
    SEL addFakeSel = NSSelectorFromString(@"addFakeMessage:");
    if (![dispatcher respondsToSelector:addFakeSel]) return;

    os_unfair_lock_lock(&gDAILiveGiftLock);
    id tpl = gLastRoomUserSeqMsgTemplate;
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    if (!tpl || ![tpl respondsToSelector:@selector(copyWithZone:)]) return;

    id seqCopy = nil;
    @try { seqCopy = [tpl copy]; } @catch (NSException *e) { return; }
    if (!seqCopy) return;
    NSString *origMethod = DAILGStr(DAILGKVC(DAILGKVC(tpl, @"common"), @"method"));
    if (origMethod.length == 0) {
        origMethod = [NSStringFromClass([tpl class]) containsString:@"RoomRank"] ? @"WebcastRoomRankMessage" : @"WebcastRoomUserSeqMessage";
    }
    id cm = DAILGBuildFreshCommonWithMethod(origMethod);
    if (cm) DAILGSafeSet(seqCopy, @"common", cm);
    DAILGInjectSelfIntoRoomUserSeqMessage(seqCopy);

    dispatch_async(dispatch_get_main_queue(), ^{
        @try { ((void (*)(id, SEL, id))objc_msgSend)(dispatcher, addFakeSel, seqCopy); } @catch (NSException *e) {}
    });
}

static id DAILGBuildFreshCommonWithMethod(NSString *methodName) {
    id common = nil;
    os_unfair_lock_lock(&gDAILiveGiftLock);
    id tpl = gLastRoomCommonTemplate;
    os_unfair_lock_unlock(&gDAILiveGiftLock);

    if (tpl && [tpl respondsToSelector:@selector(copyWithZone:)]) {
        @try { common = [tpl copy]; } @catch (NSException *e) { common = nil; }
    }
    if (!common) {
        Class cmCls = NSClassFromString(@"HTSLiveCommon");
        if (cmCls) {
            @try { common = [[cmCls alloc] init]; } @catch (NSException *e) {}
        }
    }
    if (common) {
        long long fakeMsgId = ((long long)([[NSDate date] timeIntervalSince1970] * 1000.0) * 1000LL) + (arc4random_uniform(900) + 100);
        DAILGSafeSet(common, @"msgId", @(fakeMsgId));
        DAILGSafeSet(common, @"method", methodName);
        DAILGSafeSet(common, @"isShowMsg", @YES);
        DAILGSafeSet(common, @"createTime", @((long long)([[NSDate date] timeIntervalSince1970] * 1000.0)));
    }
    return common;
}

#pragma mark - Gift Harvesting & Local Fake Message Dispatch

static void DAILGIndexGiftStruct(id giftObj, BOOL allowRareCapture) {
    if (!giftObj) return;
    DAILGInitCollectionsOnce();

    long long gid = DAILGLong(DAILGKVC(giftObj, @"id_p") ?: DAILGKVC(giftObj, @"giftID") ?: DAILGKVC(giftObj, @"giftId"));
    if (gid <= 0) return;
    NSString *gidKey = [NSString stringWithFormat:@"%lld", gid];

    os_unfair_lock_lock(&gDAILiveGiftLock);
    gGiftStructByID[gidKey] = giftObj;
    os_unfair_lock_unlock(&gDAILiveGiftLock);

    if (!allowRareCapture) return;
    long long diamonds = DAILGLong(DAILGKVC(giftObj, @"diamondCount"));
    long long effectId = DAILGLong(DAILGKVC(giftObj, @"primaryEffectId"));
    NSInteger srcType = (NSInteger)DAILGLong(DAILGKVC(giftObj, @"giftSource"));
    NSString *name = DAILGStr(DAILGKVC(giftObj, @"name"));
    if (name.length == 0) name = [NSString stringWithFormat:@"稀有大礼 #%lld", gid];

    // Capture high-value / mystery / special effect gifts (>= 1000 diamonds or special giftSource)
    BOOL isRare = (diamonds >= 1000 || (effectId > 0 && diamonds >= 500) || srcType > 0);
    if (!isRare) return;

    os_unfair_lock_lock(&gDAILiveGiftLock);
    gCapturedRareGiftStructs[gidKey] = giftObj;
    BOOL exists = NO;
    for (NSDictionary *d in gCapturedRareGiftMeta) {
        if ([d[@"giftId"] isEqualToString:gidKey]) { exists = YES; break; }
    }
    if (!exists) {
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"MM-dd HH:mm";
        NSDictionary *meta = @{
            @"giftId": gidKey,
            @"name": name,
            @"diamonds": @(diamonds),
            @"effectId": @(effectId),
            @"time": [df stringFromDate:[NSDate date]] ?: @""
        };
        [gCapturedRareGiftMeta insertObject:meta atIndex:0];
        while (gCapturedRareGiftMeta.count > 60) [gCapturedRareGiftMeta removeLastObject];
        [[NSUserDefaults standardUserDefaults] setObject:[gCapturedRareGiftMeta copy] forKey:kDAIRareGiftsPersistKey];
    }
    os_unfair_lock_unlock(&gDAILiveGiftLock);
}

static id DAILGLookupGiftStructByID(long long giftId) {
    if (giftId <= 0) return nil;
    DAILGInitCollectionsOnce();
    NSString *gidKey = [NSString stringWithFormat:@"%lld", giftId];

    os_unfair_lock_lock(&gDAILiveGiftLock);
    id found = gGiftStructByID[gidKey] ?: gCapturedRareGiftStructs[gidKey];
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    if (found) return found;

    // Fallback: inspect HTSLiveGiftStore.giftModels
    id store = gLastGiftStore;
    if (store) {
        id models = DAILGKVC(store, @"giftModels");
        if ([models isKindOfClass:[NSArray class]]) {
            for (id m in (NSArray *)models) {
                DAILGIndexGiftStruct(m, NO);
                long long mid = DAILGLong(DAILGKVC(m, @"id_p") ?: DAILGKVC(m, @"giftID") ?: DAILGKVC(m, @"giftId"));
                if (mid == giftId) return m;
            }
        }
    }
    return nil;
}

static id DAILGCloneLiveTextReplacingUser(id _Nullable origText, id newUser, NSString *fallbackPattern) {
    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
    if (origText && [origText respondsToSelector:@selector(copyWithZone:)]) {
        id copyTxt = nil;
        @try { copyTxt = [origText copy]; } @catch (NSException *e) { copyTxt = nil; }
        if (copyTxt) {
            id pieces = DAILGKVC(copyTxt, @"piecesArray");
            BOOL replacedUser = NO;
            if ([pieces isKindOfClass:[NSArray class]]) {
                for (id p in (NSArray *)pieces) {
                    id uv = DAILGKVC(p, @"userValue");
                    if (uv && newUser) {
                        DAILGSafeSet(uv, @"user", newUser);
                        replacedUser = YES;
                    }
                    // Also rewrite any embedded wealth-level badge image inside HTSLiveTextPiece.imageValue!
                    id iv = DAILGKVC(p, @"imageValue");
                    id pImg = DAILGKVC(iv, @"image");
                    if (iv && pImg && DAILGIsWealthBadgeImage(pImg)) {
                        id patchedBadge = DAILGBuildWealthBadgeImageForLevel(lv);
                        if (patchedBadge) DAILGSafeSet(iv, @"image", patchedBadge);
                    }
                }
            }
            if (replacedUser) return copyTxt;
        }
    }
    return DAILGBuildLiveText(fallbackPattern, fallbackPattern);
}

static void DAILGDispatchLocalEnterBanner(void) {
    id dispatcher = gActiveLiveDispatcher;
    if (!dispatcher || ![DAILiveLocalGift isCurrentlyActive] || ![DAIConfig shared].liveLocalEnterBannerEnabled) return;
    SEL addFakeSel = NSSelectorFromString(@"addFakeMessage:");
    if (![dispatcher respondsToSelector:addFakeSel]) return;

    Class memCls = NSClassFromString(@"HTSLiveMemberMessage");
    if (!memCls) return;

    // Prefer cloning a real VIP HTSLiveMemberMessage that already has an official native effectConfig!
    id msg = nil;
    os_unfair_lock_lock(&gDAILiveGiftLock);
    id tpl = gLastVipMemberMsgTemplate ?: gLastRoomMemberMsgTemplate;
    BOOL hasRealVipTpl = (gLastVipMemberMsgTemplate != nil);
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    if (tpl && [tpl respondsToSelector:@selector(copyWithZone:)]) {
        @try { msg = [tpl copy]; } @catch (NSException *e) { msg = nil; }
    }
    if (!msg) {
        @try { msg = [[memCls alloc] init]; } @catch (NSException *e) { return; }
    }
    if (!msg) return;

    if (hasRealVipTpl) {
        gDidFireRealVipEnterForDispatcherAddr = (uintptr_t)(__bridge void *)dispatcher;
    }

    objc_setAssociatedObject(msg, &kDAIAssocIsOurFakeMsgKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id user = DAILGBuildFakeHTSLiveUserAvoidingSelfDedupe(YES);
    NSString *nick = DAILGEffectiveDisplayNickname();
    NSString *fallbackEnter = [NSString stringWithFormat:@"%@ 来了", nick];

    id origCommon = DAILGKVC(msg, @"common");
    id origDispTxt = DAILGKVC(origCommon, @"displayText");
    id common = DAILGBuildFreshCommonWithMethod(@"WebcastMemberMessage");
    if (common) {
        id patchedDisp = DAILGCloneLiveTextReplacingUser(origDispTxt, user, fallbackEnter);
        if (patchedDisp) DAILGSafeSet(common, @"displayText", patchedDisp);
        DAILGSafeSet(common, @"describe", fallbackEnter);
        DAILGSafeSet(msg, @"common", common);
    }
    if (user) DAILGSafeSet(msg, @"user", user);
    DAILGSafeSet(msg, @"action", @(1));
    DAILGSafeSet(msg, @"isTopUser", @YES);
    DAILGSafeSet(msg, @"topUserNo", @(1));
    DAILGSafeSet(msg, @"enterType", @(1));
    DAILGSafeSet(msg, @"actionDescription", @"来了");

    // Clone & rewrite native effectConfig text/badge so Douyin plays its OWN official sliding VIP entrance banner with OUR name & Lv.xx!
    id origEffCfg = DAILGKVC(msg, @"effectConfig");
    id effCfg = nil;
    if (origEffCfg && [origEffCfg respondsToSelector:@selector(copyWithZone:)]) {
        @try { effCfg = [origEffCfg copy]; } @catch (NSException *e) { effCfg = origEffCfg; }
    }
    if (!effCfg) {
        Class effCls = NSClassFromString(@"HTSLiveMemberMessage_EffectConfig");
        if (effCls) {
            @try { effCfg = [[effCls alloc] init]; } @catch (NSException *e) {}
            if (effCfg) {
                DAILGSafeSet(effCfg, @"type", @(1));
                DAILGSafeSet(effCfg, @"stayTime", @(3000));
            }
        }
    }
    if (effCfg) {
        NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
        id patchedEffTxt = DAILGCloneLiveTextReplacingUser(DAILGKVC(effCfg, @"text"), user, [NSString stringWithFormat:@"%@ 进入了直播间", nick]);
        if (patchedEffTxt) DAILGSafeSet(effCfg, @"text", patchedEffTxt);
        id badgeImg = DAILGBuildWealthBadgeImageForLevel(lv);
        // Replace ANY wealth-level HTSLiveImage on effectConfig (icon / badge / textIcon etc.) so VIP ribbon shows Lv.75 instead of cloned template level!
        DAILGInspectPayGradeAndBadgeMetadataOnce();
        NSArray<NSString *> *ecKeys = (gEffectConfigImagePropNames.count > 0)
            ? gEffectConfigImagePropNames
            : @[@"icon", @"badge", @"textIcon", @"textIconOverlay"];
        for (NSString *ek in ecKeys) {
            id curImg = DAILGKVC(effCfg, ek);
            if (!curImg) continue;
            NSString *low = ek.lowercaseString;
            if ([low isEqualToString:@"icon"] || [low isEqualToString:@"badge"] || [low containsString:@"texticon"] || DAILGIsWealthBadgeImage(curImg)) {
                if (badgeImg) DAILGSafeSet(effCfg, ek, [badgeImg copy]);
            }
        }
        DAILGSafeSet(msg, @"effectConfig", effCfg);
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(dispatcher, addFakeSel, msg);
        } @catch (NSException *e) {}
    });
}

static BOOL DAILGDispatchLocalGift(id _Nullable giftStruct, long long giftIdFallback, NSUInteger count, id _Nullable toUserArg) {
    if (![DAILiveLocalGift isCurrentlyActive]) return NO;

    gLastTappedGiftArgClass = giftStruct ? NSStringFromClass([giftStruct class]) : @"(nil)";
    id gift = DAILGUnwrapGiftStruct(giftStruct) ?: DAILGLookupGiftStructByID(giftIdFallback);
    long long gid = giftIdFallback;
    if (gid <= 0 && gift) {
        gid = DAILGLong(DAILGKVC(gift, @"id_p") ?: DAILGKVC(gift, @"giftID") ?: DAILGKVC(gift, @"giftId"));
    }
    if (gift) DAILGIndexGiftStruct(gift, NO);

    NSUInteger effectiveCount = MAX((NSUInteger)1, count);
    long long unitDia = gift ? MAX(1LL, DAILGLong(DAILGKVC(gift, @"diamondCount"))) : 1LL;
    long long totalCost = unitDia * (long long)effectiveCount;
    NSString *giftName = gift ? DAILGStr(DAILGKVC(gift, @"name")) : @"礼物";
    if (giftName.length == 0) giftName = @"大礼";

    // Dedupe rapid double-hook within 0.12s for same giftId
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSString *gidStr = [NSString stringWithFormat:@"%lld", gid];
    os_unfair_lock_lock(&gDAILiveGiftLock);
    if (gLastComboGiftID && [gLastComboGiftID isEqualToString:gidStr] && (now - gLastComboTime) < 0.12) {
        os_unfair_lock_unlock(&gDAILiveGiftLock);
        return YES;
    }
    if (gLastComboGiftID && [gLastComboGiftID isEqualToString:gidStr] && (now - gLastComboTime) < 4.0) {
        gCurrentComboCount += (NSInteger)effectiveCount;
    } else {
        gLastComboGiftID = gidStr;
        gCurrentComboCount = (NSInteger)effectiveCount;
    }
    gLastComboTime = now;
    NSInteger comboCnt = gCurrentComboCount;
    gSessionContribution += totalCost;
    gLocalGiftsSentCount++;
    os_unfair_lock_unlock(&gDAILiveGiftLock);

    // Deduct from local virtual balance only (ZERO real diamond touch!)
    DAIConfig *cfg = [DAIConfig shared];
    long long curBal = cfg.liveLocalDiamondCurrent;
    if (curBal >= totalCost) {
        cfg.liveLocalDiamondCurrent = curBal - totalCost;
    } else {
        cfg.liveLocalDiamondCurrent = MAX(0, cfg.liveLocalDiamondConfigured - totalCost);
    }

    // Build native HTSLiveGiftMessage and dispatch via IESLiveIMMessageDispatcher.addFakeMessage:
    // ZERO custom fake UIView banners — 100% official Douyin full-screen effect + left gift tray + public chat!
    id dispatcher = gActiveLiveDispatcher;
    SEL addFakeSel = NSSelectorFromString(@"addFakeMessage:");
    if (!dispatcher || ![dispatcher respondsToSelector:addFakeSel]) {
        return YES;
    }

    Class giftMsgCls = NSClassFromString(@"HTSLiveGiftMessage");
    if (!giftMsgCls) return YES;

    id fakeMsg = nil;
    long long primaryEffId = gift ? DAILGLong(DAILGKVC(gift, @"primaryEffectId")) : 0LL;
    BOOL isBigEffectGift = (primaryEffId > 0 || unitDia >= 100);

    os_unfair_lock_lock(&gDAILiveGiftLock);
    // CRITICAL: For big full-screen effect gifts, ONLY clone a real BIG gift template (never a 1-diamond small gift template whose tray/priority suppresses effects!)
    id msgTpl = isBigEffectGift ? gLastBigGiftMsgTemplate : gLastRoomGiftMsgTemplate;
    id anchorUser = gLastRoomAnchorUser;
    os_unfair_lock_unlock(&gDAILiveGiftLock);

    if (msgTpl && [msgTpl respondsToSelector:@selector(copyWithZone:)]) {
        @try { fakeMsg = [msgTpl copy]; } @catch (NSException *e) { fakeMsg = nil; }
    }
    if (!fakeMsg) {
        @try { fakeMsg = [[giftMsgCls alloc] init]; } @catch (NSException *e) { return YES; }
    }
    if (!fakeMsg) return YES;

    objc_setAssociatedObject(fakeMsg, &kDAIAssocIsOurFakeMsgKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSString *nick = DAILGEffectiveDisplayNickname();
    NSString *descPattern = [NSString stringWithFormat:@"%@ 送出了 %@ ×%ld", nick, giftName, (long)comboCnt];
    id common = DAILGBuildFreshCommonWithMethod(@"WebcastGiftMessage");
    if (common) {
        DAILGSafeSet(common, @"describe", descPattern);
        id dispTxt = DAILGBuildLiveText(descPattern, descPattern);
        if (dispTxt) DAILGSafeSet(common, @"displayText", dispTxt);
        DAILGSafeSet(fakeMsg, @"common", common);
    }

    // CRITICAL: Avoid self-send IM deduplication by using non-self id_p (keeps exact nickname, avatar & Lv.xx badge!)
    // so Douyin's official IESLiveGiftTray & IESLiveGiftAnimationRouter play the FULL official effect & left tray!
    id senderUser = DAILGBuildFakeHTSLiveUserAvoidingSelfDedupe(YES);
    if (senderUser) DAILGSafeSet(fakeMsg, @"user", senderUser);

    id targetUser = toUserArg ?: DAILGKVC(gLastGiftStore, @"toUser") ?: anchorUser;
    if (targetUser) DAILGSafeSet(fakeMsg, @"toUser", targetUser);

    if (gift) DAILGSafeSet(fakeMsg, @"gift", gift);
    if (gid > 0) DAILGSafeSet(fakeMsg, @"giftId", @(gid));
    long long groupIdVal = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
    DAILGSafeSet(fakeMsg, @"groupId", @(groupIdVal));
    DAILGSafeSet(fakeMsg, @"comboCount", @(comboCnt));
    DAILGSafeSet(fakeMsg, @"groupCount", @(effectiveCount));
    DAILGSafeSet(fakeMsg, @"repeatCount", @(comboCnt));
    DAILGSafeSet(fakeMsg, @"repeatEnd", @(0));
    DAILGSafeSet(fakeMsg, @"totalCount", @(comboCnt));
    DAILGSafeSet(fakeMsg, @"sendType", @(0));
    DAILGSafeSet(fakeMsg, @"clientGiftSource", @(0));
    DAILGSafeSet(fakeMsg, @"forceDisplayEffects", @(1));
    DAILGSafeSet(fakeMsg, @"bannedDisplayEffects", @(0));
    DAILGSafeSet(fakeMsg, @"displayForSelf", @(1));
    DAILGSafeSet(fakeMsg, @"fanTicketCount", @(totalCost));
    DAILGSafeSet(fakeMsg, @"roomFanTicketCount", @(gSessionContribution));

    // CRITICAL FOR OFFICIAL FULL-SCREEN BIG GIFT EFFECTS:
    // Populate assetIdsArray (GPBInt64Array) with gift.primaryEffectId so Douyin's official AlphaVideo/MP4 player downloads & renders the full-screen animation!
    if (primaryEffId > 0) {
        DAILGSafeSet(fakeMsg, @"effectId", @(primaryEffId));
        id assetArr = DAILGKVC(fakeMsg, @"assetIdsArray");
        if (assetArr) {
            SEL rmSel = NSSelectorFromString(@"removeAll");
            if ([assetArr respondsToSelector:rmSel]) {
                @try { ((void (*)(id, SEL))objc_msgSend)(assetArr, rmSel); } @catch (NSException *e) {}
            }
            SEL addValSel = NSSelectorFromString(@"addValue:");
            if ([assetArr respondsToSelector:addValSel]) {
                @try { ((void (*)(id, SEL, long long))objc_msgSend)(assetArr, addValSel, primaryEffId); } @catch (NSException *e) {}
            }
        }
        // Also populate priority (if HTSLiveGiftMessage_Priority exists) so effect queue never drops it
        if (!DAILGKVC(fakeMsg, @"priority")) {
            Class prioCls = NSClassFromString(@"HTSLiveGiftMessage_Priority");
            if (prioCls) {
                id pr = nil;
                @try { pr = [[prioCls alloc] init]; } @catch (NSException *e) {}
                if (pr) {
                    DAILGSafeSet(pr, @"selfGetPriority", @(1));
                    DAILGSafeSet(pr, @"priority", @(1));
                    DAILGSafeSet(fakeMsg, @"priority", pr);
                }
            }
        }
    }

    // PRESERVE real cloned trayInfo if available; otherwise construct clean HTSLiveGiftTrayInfo with HTSLiveText
    id existingTray = DAILGKVC(fakeMsg, @"trayInfo");
    if (!existingTray) {
        Class trayCls = NSClassFromString(@"HTSLiveGiftTrayInfo");
        if (trayCls) {
            id ti = nil;
            @try { ti = [[trayCls alloc] init]; } @catch (NSException *e) {}
            if (ti) {
                id trayTxt = DAILGBuildLiveText([NSString stringWithFormat:@"送出 %@", giftName], giftName);
                if (trayTxt) DAILGSafeSet(ti, @"trayDisplayText", trayTxt);
                DAILGSafeSet(ti, @"canMirror", @YES);
                if (isBigEffectGift) DAILGSafeSet(ti, @"trayLevel", @(3));
                DAILGSafeSet(fakeMsg, @"trayInfo", ti);
            }
        }
    } else {
        id trayTxt = DAILGBuildLiveText([NSString stringWithFormat:@"送出 %@", giftName], giftName);
        if (trayTxt) DAILGSafeSet(existingTray, @"trayDisplayText", trayTxt);
    }

    gLastDispatchedGiftSummary = [NSString stringWithFormat:@"%@ (id=%lld, eff=%lld, big=%d, room=%lld, router=%@)",
                                  giftName, gid, primaryEffId, isBigEffectGift ? 1 : 0,
                                  common ? DAILGLong(DAILGKVC(common, @"roomId")) : 0LL,
                                  gActiveGiftAnimRouter ? NSStringFromClass([gActiveGiftAnimRouter class]) : @"nil"];

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(dispatcher, addFakeSel, fakeMsg);
        } @catch (NSException *e) {}

        // If big full-screen effect gift & we captured IESLive giftAnimationRouter, also notify router directly if it exposes a message/effect entry!
        id router = gActiveGiftAnimRouter;
        if (isBigEffectGift && router) {
            for (NSString *rSelName in @[@"dispatchGiftMessage:", @"receiveGiftMessage:", @"handleGiftMessage:", @"addGiftMessage:", @"playEffectWithGiftMessage:", @"playGiftAnimationWithMessage:"]) {
                SEL rs = NSSelectorFromString(rSelName);
                if ([router respondsToSelector:rs]) {
                    @try { ((void (*)(id, SEL, id))objc_msgSend)(router, rs, fakeMsg); } @catch (NSException *e) {}
                    break;
                }
            }
        }

        // Refresh gift store wallet UI & online audience rank immediately
        id store = gLastGiftStore;
        SEL updSel = NSSelectorFromString(@"diamondHasUpdated");
        if (store && [store respondsToSelector:updSel]) {
            @try { ((void (*)(id, SEL))objc_msgSend)(store, updSel); } @catch (NSException *e) {}
        }
        DAILGTriggerFakeRankUpdateNow();
    });

    return YES;
}

#pragma mark - Root-Level JSON & Protobuf Interception (100% Native UI Coverage)

static void DAILGPatchPayGradeResponseDataInPlace(id dataObj, NSInteger lv) {
    if (!dataObj) return;
    long long scoreVal = MAX(100000LL, (long long)lv * 100000LL);
    DAILGSafeSet(dataObj, @"level", @(lv));
    DAILGSafeSet(dataObj, @"score", @(scoreVal));
    DAILGSafeSet(dataObj, @"thisGradeMinDiamond", @(MAX(0LL, (long long)(lv - 1) * 100000LL)));
    DAILGSafeSet(dataObj, @"thisGradeMaxDiamond", @((long long)(lv + 1) * 100000LL));
    DAILGSafeSet(dataObj, @"gradeDescribe", [NSString stringWithFormat:@"%ld级", (long)lv]);
    for (NSString *ik in @[@"newImIconWithLevel", @"newLiveIcon"]) {
        id curImg = DAILGKVC(dataObj, ik);
        if (curImg) {
            DAILGPatchImageURLsForLevel(curImg, 0, lv);
        } else {
            id built = DAILGBuildWealthBadgeImageForLevel(lv);
            if (built) DAILGSafeSet(dataObj, ik, built);
        }
    }
}

static BOOL DAILGPatchLiveJSONObject(id obj,
                                     NSString *myUID,
                                     NSString *mySecUID,
                                     NSString *myNick,
                                     NSInteger lv,
                                     BOOL inSelfContext,
                                     BOOL inOtherUserContext,
                                     NSInteger depth) {
    if (!obj || depth > 10) return NO;
    BOOL patchedAny = NO;

    if ([obj isKindOfClass:[NSMutableArray class]]) {
        NSMutableArray *arr = (NSMutableArray *)obj;
        for (NSUInteger i = 0; i < arr.count; i++) {
            id item = arr[i];
            if ([item isKindOfClass:[NSString class]]) {
                if (inSelfContext || !inOtherUserContext) {
                    NSString *s = (NSString *)item;
                    if ([s containsString:@"grade_level"] || [s containsString:@"user_grade"] || [s containsString:@"pay_grade"]) {
                        NSString *rewritten = DAILGRewriteGradeURLString(s, 0, lv);
                        if (![rewritten isEqualToString:s]) {
                            arr[i] = rewritten;
                            patchedAny = YES;
                        }
                    }
                }
            } else if ([item isKindOfClass:[NSMutableDictionary class]] || [item isKindOfClass:[NSMutableArray class]]) {
                if (DAILGPatchLiveJSONObject(item, myUID, mySecUID, myNick, lv, inSelfContext, inOtherUserContext, depth + 1)) {
                    patchedAny = YES;
                }
            }
        }
        return patchedAny;
    }

    if (![obj isKindOfClass:[NSMutableDictionary class]]) return NO;
    NSMutableDictionary *dict = (NSMutableDictionary *)obj;

    // Detect if this dictionary represents a specific user (self vs other user!)
    BOOL isUserLikeDict = (dict[@"pay_grade"] != nil || dict[@"badge_image_list"] != nil || dict[@"badge_image_list_v2"] != nil ||
                           dict[@"public_area_badge_info"] != nil || dict[@"nickname"] != nil || dict[@"sec_uid"] != nil);
    BOOL nextSelfCtx = inSelfContext;
    BOOL nextOtherCtx = inOtherUserContext;
    if (isUserLikeDict) {
        BOOL hasOtherId = NO;
        BOOL matchedSelf = NO;
        for (NSString *ik in @[@"id", @"id_str", @"user_id", @"user_id_str", @"uid"]) {
            NSString *v = DAILGStr(dict[ik]);
            if (v.length > 0 && ![v isEqualToString:@"0"]) {
                if (myUID.length > 0 && [v isEqualToString:myUID]) { matchedSelf = YES; break; }
                hasOtherId = YES;
            }
        }
        if (!matchedSelf && mySecUID.length > 0) {
            NSString *sv = DAILGStr(dict[@"sec_uid"]);
            if (sv.length > 0) {
                if ([sv isEqualToString:mySecUID]) matchedSelf = YES;
                else hasOtherId = YES;
            }
        }
        if (!matchedSelf && !hasOtherId && myNick.length > 0) {
            NSString *nv = DAILGStr(dict[@"nickname"]);
            if (nv.length > 0 && [nv isEqualToString:myNick]) matchedSelf = YES;
        }
        if (matchedSelf) {
            nextSelfCtx = YES;
            nextOtherCtx = NO;
        } else if (hasOtherId) {
            nextSelfCtx = NO;
            nextOtherCtx = YES;
        }
    }

    // Any pay_grade / honor_level / toolbar grade dict NOT inside another user's dict belongs to self!
    BOOL looksLikeGradeObj = (dict[@"grade_describe"] != nil || dict[@"new_im_icon_with_level"] != nil ||
                              dict[@"im_icon_with_level"] != nil || dict[@"this_grade_min_diamond"] != nil ||
                              dict[@"upgrade_need_consume"] != nil || dict[@"grade_banner"] != nil ||
                              dict[@"next_diamond"] != nil || dict[@"honor_level"] != nil ||
                              dict[@"current_level"] != nil || dict[@"grade_level"] != nil ||
                              dict[@"pay_grade_level"] != nil);
    if (!nextOtherCtx && looksLikeGradeObj) {
        nextSelfCtx = YES;
    }

    if (nextSelfCtx && !nextOtherCtx) {
        // STRICT IN-PLACE SCALAR & URL REWRITE ONLY (zero dict replacement, zero dropped fields -> never breaks chat!)
        if (looksLikeGradeObj) {
            long long scoreVal = MAX(100000LL, (long long)lv * 100000LL);
            if ([dict[@"level"] isKindOfClass:[NSNumber class]]) dict[@"level"] = @(lv);
            if ([dict[@"grade_level"] isKindOfClass:[NSNumber class]]) dict[@"grade_level"] = @(lv);
            if ([dict[@"pay_grade_level"] isKindOfClass:[NSNumber class]]) dict[@"pay_grade_level"] = @(lv);
            if ([dict[@"current_level"] isKindOfClass:[NSNumber class]]) dict[@"current_level"] = @(lv);
            if ([dict[@"honor_level"] isKindOfClass:[NSNumber class]]) dict[@"honor_level"] = @(lv);
            if ([dict[@"score"] isKindOfClass:[NSNumber class]]) dict[@"score"] = @(scoreVal);
            if ([dict[@"total_diamond_count"] isKindOfClass:[NSNumber class]]) dict[@"total_diamond_count"] = @(scoreVal);
            if ([dict[@"this_grade_min_diamond"] isKindOfClass:[NSNumber class]]) dict[@"this_grade_min_diamond"] = @(MAX(0LL, (long long)(lv - 1) * 100000LL));
            if ([dict[@"this_grade_max_diamond"] isKindOfClass:[NSNumber class]]) dict[@"this_grade_max_diamond"] = @((long long)(lv + 1) * 100000LL);
            if ([dict[@"next_diamond"] isKindOfClass:[NSNumber class]]) dict[@"next_diamond"] = @((long long)(lv + 1) * 100000LL);
            if ([dict[@"grade_describe"] isKindOfClass:[NSString class]]) dict[@"grade_describe"] = [NSString stringWithFormat:@"%ld级", (long)lv];
            if ([dict[@"name"] isKindOfClass:[NSString class]] && [(NSString *)dict[@"name"] containsString:@"Lv"]) {
                dict[@"name"] = [NSString stringWithFormat:@"Lv.%ld", (long)lv];
            }
            patchedAny = YES;
        }

        // In-place update of wealth badge image content (when uri/url_list contains grade_level or image_type == 1)
        NSString *uriStr = DAILGStr(dict[@"uri"]);
        BOOL isGradeImgDict = ((dict[@"image_type"] != nil && DAILGLong(dict[@"image_type"]) == 1) ||
                               [uriStr containsString:@"grade_level"] || [uriStr containsString:@"user_grade"]);
        if (isGradeImgDict && [dict[@"content"] isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *cd = dict[@"content"];
            if ([cd[@"level"] isKindOfClass:[NSNumber class]]) cd[@"level"] = @(lv);
            if ([cd[@"name"] isKindOfClass:[NSString class]]) cd[@"name"] = [NSString stringWithFormat:@"%ld", (long)lv];
            if ([cd[@"alternative_text"] isKindOfClass:[NSString class]]) cd[@"alternative_text"] = [NSString stringWithFormat:@"荣誉等级%ld级", (long)lv];
            patchedAny = YES;
        }
    }

    // Recurse into child containers (strictly rewriting grade_level URLs in-place when NOT inside another user!)
    NSArray *keys = [dict allKeys];
    for (id k in keys) {
        id v = dict[k];
        if ([v isKindOfClass:[NSMutableDictionary class]] || [v isKindOfClass:[NSMutableArray class]]) {
            if (DAILGPatchLiveJSONObject(v, myUID, mySecUID, myNick, lv, nextSelfCtx, nextOtherCtx, depth + 1)) {
                patchedAny = YES;
            }
        } else if (!nextOtherCtx && [v isKindOfClass:[NSString class]]) {
            NSString *sv = (NSString *)v;
            if ([sv containsString:@"grade_level"] || [sv containsString:@"user_grade"] || [sv containsString:@"pay_grade"]) {
                NSString *rw = DAILGRewriteGradeURLString(sv, 0, lv);
                if (![rw isEqualToString:sv]) {
                    dict[k] = rw;
                    patchedAny = YES;
                }
            }
        }
    }
    return patchedAny;
}

static void DAILGPatchParsedGPBMessage(id msgObj) {
    if (!msgObj || ![DAILiveLocalGift isCurrentlyActive]) return;
    const char *rawName = object_getClassName(msgObj);
    if (!rawName) return;
    // ONLY patch self-only HTSLivePayGradeResponse / HTSLivePayGradeResponse_Data at PB parse time (never touch HTSLiveChatMessage so comments never break!)
    if (strcmp(rawName, "HTSLivePayGradeResponse_Data") == 0) {
        DAILGPatchPayGradeResponseDataInPlace(msgObj, [DAIConfig shared].liveLocalWealthLevel);
        gGPBSelfPatchedCount++;
        return;
    }
    if (strcmp(rawName, "HTSLivePayGradeResponse") == 0) {
        id dataObj = DAILGKVC(msgObj, @"data_p") ?: DAILGKVC(msgObj, @"data");
        if (dataObj) {
            DAILGPatchPayGradeResponseDataInPlace(dataObj, [DAIConfig shared].liveLocalWealthLevel);
            gGPBSelfPatchedCount++;
        }
        return;
    }
}

#pragma mark - Verified 40.6.0 IESLive Hooks (Zero Real Billing Hard Lock!)

static void DAILGObserveIncomingLiveMessage(id dispatcher, id msg) {
    if (dispatcher) {
        BOOL roomChanged = ((uintptr_t)(__bridge void *)dispatcher != gLastEnterBannerDispatcherAddr);
        gActiveLiveDispatcher = dispatcher;
        if (roomChanged) {
            gLastEnterBannerDispatcherAddr = (uintptr_t)(__bridge void *)dispatcher;
            os_unfair_lock_lock(&gDAILiveGiftLock);
            gSessionContribution = 0;
            gLastRoomCommonTemplate = nil;
            gLastRoomAnchorUser = nil;
            gLastRoomGiftMsgTemplate = nil;
            os_unfair_lock_unlock(&gDAILiveGiftLock);
            if ([DAILiveLocalGift isCurrentlyActive] && [DAIConfig shared].liveLocalEnterBannerEnabled) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    DAILGDispatchLocalEnterBanner();
                });
            }
        }
    }
    if (!msg) return;

    // NEVER harvest our own injected fake messages back as room templates!
    if ([objc_getAssociatedObject(msg, &kDAIAssocIsOurFakeMsgKey) boolValue]) return;

    NSString *cn = NSStringFromClass([msg class]);
    if (cn.length > 0 && gSeenLiveMsgClasses && gSeenLiveMsgClasses.count < 16) {
        os_unfair_lock_lock(&gDAILiveGiftLock);
        [gSeenLiveMsgClasses addObject:cn];
        os_unfair_lock_unlock(&gDAILiveGiftLock);
    }

    // Capture room common template (for authentic roomId)
    id cm = DAILGKVC(msg, @"common");
    if (cm && DAILGLong(DAILGKVC(cm, @"roomId")) > 0) {
        os_unfair_lock_lock(&gDAILiveGiftLock);
        if (!gLastRoomCommonTemplate) gLastRoomCommonTemplate = cm;
        os_unfair_lock_unlock(&gDAILiveGiftLock);
    }

    // Harvest real other users' badges/payGrade; NEVER mutate HTSLiveChatMessage so sent comments ALWAYS display!
    BOOL isChatMsg = [cn isEqualToString:@"HTSLiveChatMessage"];
    id msgUser = DAILGKVC(msg, @"user");
    if (msgUser) {
        if (!DAILGIsSelfLiveUser(msgUser)) {
            DAILGHarvestBadgesFromNonSelfUser(msgUser);
        } else if (!isChatMsg) {
            DAILGPatchSelfUserInPlace(msgUser);
        }
    }
    if (!isChatMsg) {
        id dispTxtObj = DAILGKVC(cm, @"displayText");
        id piecesArr = DAILGKVC(dispTxtObj, @"piecesArray");
        if ([piecesArr isKindOfClass:[NSArray class]]) {
            for (id p in (NSArray *)piecesArr) {
                id uv = DAILGKVC(p, @"userValue");
                id pu = DAILGKVC(uv, @"user");
                if (!pu) continue;
                if (!DAILGIsSelfLiveUser(pu)) {
                    DAILGHarvestBadgesFromNonSelfUser(pu);
                } else {
                    DAILGPatchSelfUserInPlace(pu);
                }
            }
        }
    }

    if ([cn isEqualToString:@"HTSLiveGiftMessage"]) {
        id giftObj = DAILGKVC(msg, @"gift");
        if (giftObj) DAILGIndexGiftStruct(giftObj, YES);
        id toU = DAILGKVC(msg, @"toUser");
        long long eff = giftObj ? DAILGLong(DAILGKVC(giftObj, @"primaryEffectId")) : 0LL;
        os_unfair_lock_lock(&gDAILiveGiftLock);
        if (!gLastRoomGiftMsgTemplate) gLastRoomGiftMsgTemplate = msg;
        if (eff > 0 && !gLastBigGiftMsgTemplate) gLastBigGiftMsgTemplate = msg;
        if (toU && !gLastRoomAnchorUser) gLastRoomAnchorUser = toU;
        if (!gLastRealGiftSampleDesc) {
            id cObj = DAILGKVC(msg, @"common");
            gLastRealGiftSampleDesc = [NSString stringWithFormat:@"method=%@ gid=%lld grp=%lld rep=%lld end=%lld sendType=%lld hasGift=%d hasTray=%d",
                                       DAILGStr(DAILGKVC(cObj, @"method")),
                                       DAILGLong(DAILGKVC(msg, @"giftId")),
                                       DAILGLong(DAILGKVC(msg, @"groupId")),
                                       DAILGLong(DAILGKVC(msg, @"repeatCount")),
                                       DAILGLong(DAILGKVC(msg, @"repeatEnd")),
                                       DAILGLong(DAILGKVC(msg, @"sendType")),
                                       giftObj ? 1 : 0,
                                       DAILGKVC(msg, @"trayInfo") ? 1 : 0];
        }
        os_unfair_lock_unlock(&gDAILiveGiftLock);
    } else if ([cn isEqualToString:@"HTSLiveMemberMessage"]) {
        BOOL justCapturedVipTpl = NO;
        os_unfair_lock_lock(&gDAILiveGiftLock);
        if (!gLastRoomMemberMsgTemplate) gLastRoomMemberMsgTemplate = msg;
        id ec = DAILGKVC(msg, @"effectConfig");
        if (ec && (!gLastVipMemberMsgTemplate || DAILGKVC(ec, @"background") != nil)) {
            if (!gLastVipMemberMsgTemplate) justCapturedVipTpl = YES;
            gLastVipMemberMsgTemplate = msg;
        }
        os_unfair_lock_unlock(&gDAILiveGiftLock);
        uintptr_t curAddr = (uintptr_t)(__bridge void *)dispatcher;
        if (justCapturedVipTpl && [DAILiveLocalGift isCurrentlyActive] && [DAIConfig shared].liveLocalEnterBannerEnabled &&
            gDidFireRealVipEnterForDispatcherAddr != curAddr) {
            gDidFireRealVipEnterForDispatcherAddr = curAddr;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                DAILGDispatchLocalEnterBanner();
            });
        }
    } else if ([cn containsString:@"UserSeq"] || [cn containsString:@"RoomRank"] || [cn containsString:@"AudienceRank"]) {
        os_unfair_lock_lock(&gDAILiveGiftLock);
        gLastRoomUserSeqMsgTemplate = msg;
        os_unfair_lock_unlock(&gDAILiveGiftLock);
        DAILGInjectSelfIntoRoomUserSeqMessage(msg);
    }
}

static void DAILGInstallVerifiedHooks(void) {
    // 1. IESLiveGiveGiftStore (Primary native gift panel send hook)
    Class giveStoreCls = NSClassFromString(@"IESLiveGiveGiftStore");
    if (giveStoreCls) {
        SEL s1 = NSSelectorFromString(@"sendGift:count:toUser:params:extraTrack:successCallback:errorCallback:");
        Method m1 = class_getInstanceMethod(giveStoreCls, s1);
        if (m1) {
            __block IMP orig1 = method_getImplementation(m1);
            IMP repl1 = imp_implementationWithBlock(^(id selfObj, id gift, NSUInteger count, id toUser, id params, id extraTrack, id successCb, id errorCb) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    os_unfair_lock_lock(&gDAILiveGiftLock);
                    gRealBillingBlockedCount++;
                    os_unfair_lock_unlock(&gDAILiveGiftLock);
                    DAILGDispatchLocalGift(gift, 0, count, toUser);
                    return; // HARD LOCK: NEVER call orig real billing!
                }
                if (orig1) ((void (*)(id, SEL, id, NSUInteger, id, id, id, id, id))orig1)(selfObj, s1, gift, count, toUser, params, extraTrack, successCb, errorCb);
            });
            IMP actual = DAISafeSwizzle(giveStoreCls, s1, NO, 'v', "@q@@@@@", repl1);
            if (actual) { orig1 = actual; DAILGLogHook(@"IESLiveGiveGiftStore", @"sendGift:count:toUser:...", YES, DAILGMethodDesc(giveStoreCls, s1)); }
            else { imp_removeBlock(repl1); DAILGLogHook(@"IESLiveGiveGiftStore", @"sendGift:count:toUser:...", NO, DAILGMethodDesc(giveStoreCls, s1)); }
        }

        SEL s2 = NSSelectorFromString(@"sendWithConfig:params:isFirstCombo:callback:");
        Method m2 = class_getInstanceMethod(giveStoreCls, s2);
        if (m2) {
            __block IMP orig2 = method_getImplementation(m2);
            IMP repl2 = imp_implementationWithBlock(^(id selfObj, id config, id params, BOOL isFirstCombo, id callback) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    os_unfair_lock_lock(&gDAILiveGiftLock);
                    gRealBillingBlockedCount++;
                    os_unfair_lock_unlock(&gDAILiveGiftLock);
                    id gift = DAILGKVC(config, @"gift") ?: DAILGKVC(config, @"giftModel") ?: DAILGKVC(config, @"giftStruct");
                    long long gid = DAILGLong(DAILGKVC(config, @"giftID") ?: DAILGKVC(config, @"giftId") ?: ([params isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)params)[@"gift_id"] : nil));
                    NSUInteger cnt = (NSUInteger)MAX(1LL, DAILGLong(DAILGKVC(config, @"count") ?: DAILGKVC(config, @"groupCount")));
                    id toUser = DAILGKVC(config, @"toUser");
                    DAILGDispatchLocalGift(gift, gid, cnt, toUser);
                    return; // HARD LOCK: NEVER call orig real billing!
                }
                if (orig2) ((void (*)(id, SEL, id, id, BOOL, id))orig2)(selfObj, s2, config, params, isFirstCombo, callback);
            });
            IMP actual = DAISafeSwizzle(giveStoreCls, s2, NO, 'v', "@@B@", repl2);
            if (actual) { orig2 = actual; DAILGLogHook(@"IESLiveGiveGiftStore", @"sendWithConfig:params:isFirstCombo:callback:", YES, DAILGMethodDesc(giveStoreCls, s2)); }
            else { imp_removeBlock(repl2); DAILGLogHook(@"IESLiveGiveGiftStore", @"sendWithConfig:params:isFirstCombo:callback:", NO, DAILGMethodDesc(giveStoreCls, s2)); }
        }
    }

    // 2. IESLiveSendGiftAPIImpl & IESLiveVSSendGiftAPIImpl (API-level Hard Lock — 0.00% real diamond leakage!)
    Class sendApiCls = NSClassFromString(@"IESLiveSendGiftAPIImpl");
    if (sendApiCls) {
        SEL sApi = NSSelectorFromString(@"sendGiftWithGiftId:config:count:sendType:sendScene:extra:callback:");
        Method mApi = class_getInstanceMethod(sendApiCls, sApi);
        if (mApi) {
            __block IMP origApi = method_getImplementation(mApi);
            IMP replApi = imp_implementationWithBlock(^(id selfObj, id giftIdObj, id config, NSInteger count, NSInteger sendType, NSUInteger sendScene, id extra, id callback) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    os_unfair_lock_lock(&gDAILiveGiftLock);
                    gRealBillingBlockedCount++;
                    os_unfair_lock_unlock(&gDAILiveGiftLock);
                    id gift = DAILGKVC(config, @"gift") ?: DAILGKVC(config, @"giftModel");
                    DAILGDispatchLocalGift(gift, DAILGLong(giftIdObj), (NSUInteger)MAX(1, count), DAILGKVC(config, @"toUser"));
                    return; // HARD LOCK!
                }
                if (origApi) ((void (*)(id, SEL, id, id, NSInteger, NSInteger, NSUInteger, id, id))origApi)(selfObj, sApi, giftIdObj, config, count, sendType, sendScene, extra, callback);
            });
            IMP actual = DAISafeSwizzle(sendApiCls, sApi, NO, 'v', "@@qqq@@", replApi);
            if (actual) { origApi = actual; DAILGLogHook(@"IESLiveSendGiftAPIImpl", @"sendGiftWithGiftId:...", YES, DAILGMethodDesc(sendApiCls, sApi)); }
            else { imp_removeBlock(replApi); DAILGLogHook(@"IESLiveSendGiftAPIImpl", @"sendGiftWithGiftId:...", NO, DAILGMethodDesc(sendApiCls, sApi)); }
        }
    }

    Class vsApiCls = NSClassFromString(@"IESLiveVSSendGiftAPIImpl");
    if (vsApiCls) {
        SEL sVs = NSSelectorFromString(@"sendGiftWithParams:completion:");
        Method mVs = class_getInstanceMethod(vsApiCls, sVs);
        if (mVs) {
            __block IMP origVs = method_getImplementation(mVs);
            IMP replVs = imp_implementationWithBlock(^(id selfObj, id params, id completion) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    os_unfair_lock_lock(&gDAILiveGiftLock);
                    gRealBillingBlockedCount++;
                    os_unfair_lock_unlock(&gDAILiveGiftLock);
                    long long gid = [params isKindOfClass:[NSDictionary class]] ? DAILGLong(((NSDictionary *)params)[@"gift_id"]) : 0;
                    DAILGDispatchLocalGift(nil, gid, 1, nil);
                    return; // HARD LOCK!
                }
                if (origVs) ((void (*)(id, SEL, id, id))origVs)(selfObj, sVs, params, completion);
            });
            IMP actual = DAISafeSwizzle(vsApiCls, sVs, NO, 'v', "@@", replVs);
            if (actual) { origVs = actual; DAILGLogHook(@"IESLiveVSSendGiftAPIImpl", @"sendGiftWithParams:completion:", YES, DAILGMethodDesc(vsApiCls, sVs)); }
            else { imp_removeBlock(replVs); }
        }
    }

    // 3. IESLiveWalletModel (Local virtual diamond display)
    Class walletCls = NSClassFromString(@"IESLiveWalletModel");
    if (walletCls) {
        SEL sX10 = NSSelectorFromString(@"diamondNumX10");
        Method mX10 = class_getInstanceMethod(walletCls, sX10);
        if (mX10) {
            __block IMP origX10 = method_getImplementation(mX10);
            IMP replX10 = imp_implementationWithBlock(^long long(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    return [DAIConfig shared].liveLocalDiamondCurrent * 10LL;
                }
                return origX10 ? ((long long (*)(id, SEL))origX10)(selfObj, sX10) : 0;
            });
            IMP actual = DAISafeSwizzle(walletCls, sX10, NO, 'q', "", replX10);
            if (actual) { origX10 = actual; DAILGLogHook(@"IESLiveWalletModel", @"diamondNumX10", YES, DAILGMethodDesc(walletCls, sX10)); }
            else { imp_removeBlock(replX10); }
        }

        SEL sNum = NSSelectorFromString(@"diamondNum");
        Method mNum = class_getInstanceMethod(walletCls, sNum);
        if (mNum) {
            __block IMP origNum = method_getImplementation(mNum);
            IMP replNum = imp_implementationWithBlock(^double(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    return (double)[DAIConfig shared].liveLocalDiamondCurrent;
                }
                return origNum ? ((double (*)(id, SEL))origNum)(selfObj, sNum) : 0.0;
            });
            IMP actual = DAISafeSwizzle(walletCls, sNum, NO, 'd', "", replNum);
            if (actual) { origNum = actual; DAILGLogHook(@"IESLiveWalletModel", @"diamondNum", YES, DAILGMethodDesc(walletCls, sNum)); }
            else { imp_removeBlock(replNum); }
        }

        SEL sStr = NSSelectorFromString(@"diamondNumDisplayString");
        Method mStr = class_getInstanceMethod(walletCls, sStr);
        if (mStr) {
            __block IMP origStr = method_getImplementation(mStr);
            IMP replStr = imp_implementationWithBlock(^id(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    return [NSString stringWithFormat:@"%lld", [DAIConfig shared].liveLocalDiamondCurrent];
                }
                return origStr ? ((id (*)(id, SEL))origStr)(selfObj, sStr) : @"0";
            });
            IMP actual = DAISafeSwizzle(walletCls, sStr, NO, '@', "", replStr);
            if (actual) { origStr = actual; DAILGLogHook(@"IESLiveWalletModel", @"diamondNumDisplayString", YES, DAILGMethodDesc(walletCls, sStr)); }
            else { imp_removeBlock(replStr); }
        }
    }

    // 4. IESLiveIMMessageDispatcher (Capture dispatcher + harvest rare gifts & payGrade templates!)
    Class dispCls = NSClassFromString(@"IESLiveIMMessageDispatcher");
    if (dispCls) {
        SEL sDisp = NSSelectorFromString(@"messageDidDispatch:");
        Method mDisp = class_getInstanceMethod(dispCls, sDisp);
        if (mDisp) {
            __block IMP origDisp = method_getImplementation(mDisp);
            IMP replDisp = imp_implementationWithBlock(^(id selfObj, id msg) {
                if (origDisp) ((void (*)(id, SEL, id))origDisp)(selfObj, sDisp, msg);
                DAILGObserveIncomingLiveMessage(selfObj, msg);
            });
            IMP actual = DAISafeSwizzle(dispCls, sDisp, NO, 'v', "@", replDisp);
            if (actual) { origDisp = actual; DAILGLogHook(@"IESLiveIMMessageDispatcher", @"messageDidDispatch:", YES, DAILGMethodDesc(dispCls, sDisp)); }
            else { imp_removeBlock(replDisp); }
        }

        SEL sFilt = NSSelectorFromString(@"filterBeforeDispatchMessage:");
        Method mFilt = class_getInstanceMethod(dispCls, sFilt);
        if (mFilt) {
            __block IMP origFilt = method_getImplementation(mFilt);
            IMP replFilt = imp_implementationWithBlock(^BOOL(id selfObj, id msg) {
                DAILGObserveIncomingLiveMessage(selfObj, msg);
                return origFilt ? ((BOOL (*)(id, SEL, id))origFilt)(selfObj, sFilt, msg) : NO;
            });
            IMP actual = DAISafeSwizzle(dispCls, sFilt, NO, 'B', "@", replFilt);
            if (actual) { origFilt = actual; DAILGLogHook(@"IESLiveIMMessageDispatcher", @"filterBeforeDispatchMessage:", YES, DAILGMethodDesc(dispCls, sFilt)); }
            else { imp_removeBlock(replFilt); }
        }
    }

    // 5. HTSLiveGiftStore (Capture live gift catalog & toUser)
    Class giftStoreCls = NSClassFromString(@"HTSLiveGiftStore");
    if (giftStoreCls) {
        SEL sGm = NSSelectorFromString(@"giftModels");
        Method mGm = class_getInstanceMethod(giftStoreCls, sGm);
        if (mGm) {
            __block IMP origGm = method_getImplementation(mGm);
            IMP replGm = imp_implementationWithBlock(^id(id selfObj) {
                gLastGiftStore = selfObj;
                id arr = origGm ? ((id (*)(id, SEL))origGm)(selfObj, sGm) : nil;
                if ([arr isKindOfClass:[NSArray class]] && ((NSArray *)arr).count > 0 && gGiftStructByID.count < 5) {
                    for (id item in (NSArray *)arr) DAILGIndexGiftStruct(item, NO);
                }
                return arr;
            });
            IMP actual = DAISafeSwizzle(giftStoreCls, sGm, NO, '@', "", replGm);
            if (actual) { origGm = actual; DAILGLogHook(@"HTSLiveGiftStore", @"giftModels", YES, DAILGMethodDesc(giftStoreCls, sGm)); }
            else { imp_removeBlock(replGm); }
        }
    }

    // 6. IESLiveAudienceListModel (Online audience Rank #1 sync when local contribution > 0)
    Class audCls = NSClassFromString(@"IESLiveAudienceListModel");
    if (audCls) {
        for (NSString *selName in @[@"audiences", @"bestAudiences"]) {
            SEL sAud = NSSelectorFromString(selName);
            Method mAud = class_getInstanceMethod(audCls, sAud);
            if (!mAud) continue;
            __block IMP origAud = method_getImplementation(mAud);
            IMP replAud = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origAud ? ((id (*)(id, SEL))origAud)(selfObj, sAud) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && [DAIConfig shared].liveLocalSyncRankEnabled &&
                    gSessionContribution > 0 && [raw isKindOfClass:[NSArray class]] && ((NSArray *)raw).count > 0) {
                    NSArray *origArr = (NSArray *)raw;
                    id firstEntry = origArr.firstObject;
                    if (firstEntry && [firstEntry respondsToSelector:@selector(copyWithZone:)]) {
                        id myEntry = nil;
                        @try { myEntry = [firstEntry copy]; } @catch (NSException *e) { myEntry = nil; }
                        if (myEntry) {
                            id fakeU = DAILGBuildFakeHTSLiveUser();
                            if (fakeU) DAILGSafeSet(myEntry, @"user", fakeU);
                            DAILGSafeSet(myEntry, @"rank", @(1));
                            DAILGSafeSet(myEntry, @"score", @(gSessionContribution));
                            DAILGSafeSet(myEntry, @"gapDescription", [NSString stringWithFormat:@"%lld 钻", gSessionContribution]);
                            NSMutableArray *mut = [NSMutableArray arrayWithObject:myEntry];
                            for (id existing in origArr) {
                                id eu = DAILGKVC(existing, @"user");
                                NSString *euid = DAILGStr(DAILGKVC(eu, @"id_p") ?: DAILGKVC(eu, @"userID"));
                                NSString *myUid = DAILGStr(DAILGKVC(DAILGRealLoginUser(), @"userID"));
                                if (myUid.length > 0 && [euid isEqualToString:myUid]) continue;
                                [mut addObject:existing];
                            }
                            return mut;
                        }
                    }
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(audCls, sAud, NO, '@', "", replAud);
            if (actual) { origAud = actual; DAILGLogHook(@"IESLiveAudienceListModel", selName, YES, DAILGMethodDesc(audCls, sAud)); }
            else { imp_removeBlock(replAud); }
        }
    }

    // 6b. HTSLiveUser -payGrade, -hasPayGrade, -level, -badgeImageListArray & -badgeImageListV2Array (Force-resolve GPBMessage @dynamic methods FIRST!)
    DAILGInspectPayGradeAndBadgeMetadataOnce();
    Class liveUserCls = NSClassFromString(@"HTSLiveUser");
    if (liveUserCls) {
        // CRITICAL: GPBMessage @dynamic getters are attached lazily via resolveInstanceMethod: on first call!
        id dummyUser = nil;
        @try { dummyUser = [[liveUserCls alloc] init]; } @catch (NSException *e) {}
        if (dummyUser) {
            for (NSString *k in @[@"id_p", @"idStr", @"secUid", @"nickname",
                                  @"payGrade", @"hasPayGrade", @"level",
                                  @"badgeImageListArray", @"badgeImageListArray_Count",
                                  @"badgeImageListV2Array", @"badgeImageListV2Array_Count",
                                  @"publicAreaBadgeInfo", @"hasPublicAreaBadgeInfo"]) {
                @try { (void)[dummyUser valueForKey:k]; } @catch (NSException *e) {}
            }
        }

        SEL sHasPG = NSSelectorFromString(@"hasPayGrade");
        Method mHasPG = class_getInstanceMethod(liveUserCls, sHasPG);
        if (mHasPG) {
            __block IMP origHasPG = method_getImplementation(mHasPG);
            IMP replHasPG = imp_implementationWithBlock(^BOOL(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInPayGradeHook && DAILGIsSelfLiveUser(selfObj)) {
                    return YES;
                }
                return origHasPG ? ((BOOL (*)(id, SEL))origHasPG)(selfObj, sHasPG) : NO;
            });
            IMP actual = DAISafeSwizzle(liveUserCls, sHasPG, NO, 'B', "", replHasPG);
            if (actual) { origHasPG = actual; DAILGLogHook(@"HTSLiveUser", @"hasPayGrade", YES, DAILGMethodDesc(liveUserCls, sHasPG)); }
            else { imp_removeBlock(replHasPG); }
        }

        SEL sPG = NSSelectorFromString(@"payGrade");
        Method mPG = class_getInstanceMethod(liveUserCls, sPG);
        if (mPG) {
            __block IMP origPG = method_getImplementation(mPG);
            IMP replPG = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origPG ? ((id (*)(id, SEL))origPG)(selfObj, sPG) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInPayGradeHook && DAILGIsSelfLiveUser(selfObj)) {
                    gDAILGInPayGradeHook = YES;
                    id patched = DAILGBuildCustomPayGradeFromBase(raw);
                    gDAILGInPayGradeHook = NO;
                    if (patched) return patched;
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(liveUserCls, sPG, NO, '@', "", replPG);
            if (actual) { origPG = actual; DAILGLogHook(@"HTSLiveUser", @"payGrade", YES, DAILGMethodDesc(liveUserCls, sPG)); }
            else { imp_removeBlock(replPG); }
        }

        SEL sLv = NSSelectorFromString(@"level");
        Method mLv = class_getInstanceMethod(liveUserCls, sLv);
        if (mLv) {
            __block IMP origLv = method_getImplementation(mLv);
            IMP replLv = imp_implementationWithBlock(^int(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive] && DAILGIsSelfLiveUser(selfObj)) {
                    return (int)[DAIConfig shared].liveLocalWealthLevel;
                }
                return origLv ? ((int (*)(id, SEL))origLv)(selfObj, sLv) : 0;
            });
            IMP actual = DAISafeSwizzle(liveUserCls, sLv, NO, 'q', "", replLv);
            if (actual) { origLv = actual; DAILGLogHook(@"HTSLiveUser", @"level", YES, DAILGMethodDesc(liveUserCls, sLv)); }
            else { imp_removeBlock(replLv); }
        }

        for (NSString *bSelName in @[@"badgeImageListArray", @"badgeImageListV2Array"]) {
            SEL sBadge = NSSelectorFromString(bSelName);
            Method mBadge = class_getInstanceMethod(liveUserCls, sBadge);
            if (!mBadge) continue;
            __block IMP origBadge = method_getImplementation(mBadge);
            IMP replBadge = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origBadge ? ((id (*)(id, SEL))origBadge)(selfObj, sBadge) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInBadgeListHook && DAILGIsSelfLiveUser(selfObj)) {
                    gDAILGInBadgeListHook = YES;
                    NSMutableArray *patched = DAILGInjectWealthBadgeIntoArray(raw, [DAIConfig shared].liveLocalWealthLevel);
                    gDAILGInBadgeListHook = NO;
                    if (patched) return patched;
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(liveUserCls, sBadge, NO, '@', "", replBadge);
            if (actual) { origBadge = actual; DAILGLogHook(@"HTSLiveUser", bSelName, YES, DAILGMethodDesc(liveUserCls, sBadge)); }
            else { imp_removeBlock(replBadge); }
        }

        // NOTE: Do NOT hook badgeImageListArray_Count / badgeImageListV2Array_Count (keeps GPB internal count 100% consistent for chat messages!)

        // Hook HTSLiveUser.publicAreaBadgeInfo (40.6.0 public chat / comments wealth badge source — in-place URL patch only!)
        SEL sPub = NSSelectorFromString(@"publicAreaBadgeInfo");
        Method mPub = class_getInstanceMethod(liveUserCls, sPub);
        if (mPub) {
            __block IMP origPub = method_getImplementation(mPub);
            IMP replPub = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origPub ? ((id (*)(id, SEL))origPub)(selfObj, sPub) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInPublicBadgeHook && raw && DAILGIsSelfLiveUser(selfObj)) {
                    gDAILGInPublicBadgeHook = YES;
                    id patched = DAILGPatchPublicAreaBadgeInfo(raw, [DAIConfig shared].liveLocalWealthLevel);
                    gDAILGInPublicBadgeHook = NO;
                    if (patched) return patched;
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(liveUserCls, sPub, NO, '@', "", replPub);
            if (actual) { origPub = actual; DAILGLogHook(@"HTSLiveUser", @"publicAreaBadgeInfo", YES, DAILGMethodDesc(liveUserCls, sPub)); }
            else { imp_removeBlock(replPub); }
        }
    }

    // 6b2. Hook HTSLivePayGradeResponse_Data REAL verified 40.6.0 properties!
    // Verified fields from 40.6.0 runtime: score, level, thisGradeMinDiamond, thisGradeMaxDiamond, gradeDescribe, newImIconWithLevel, hasNewImIconWithLevel, newLiveIcon, hasNewLiveIcon
    Class pgRespCls = NSClassFromString(@"HTSLivePayGradeResponse_Data");
    if (pgRespCls) {
        id dummyResp = nil;
        @try { dummyResp = [[pgRespCls alloc] init]; } @catch (NSException *e) {}
        if (dummyResp) {
            for (NSString *k in @[@"level", @"score", @"thisGradeMinDiamond", @"thisGradeMaxDiamond",
                                  @"gradeDescribe", @"newImIconWithLevel", @"hasNewImIconWithLevel",
                                  @"newLiveIcon", @"hasNewLiveIcon"]) {
                @try { (void)[dummyResp valueForKey:k]; } @catch (NSException *e) {}
            }
        }
        SEL sRLv = NSSelectorFromString(@"level");
        Method mRLv = class_getInstanceMethod(pgRespCls, sRLv);
        if (mRLv) {
            __block IMP origRLv = method_getImplementation(mRLv);
            IMP replRLv = imp_implementationWithBlock(^long long(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) return (long long)[DAIConfig shared].liveLocalWealthLevel;
                return origRLv ? ((long long (*)(id, SEL))origRLv)(selfObj, sRLv) : 0;
            });
            IMP actual = DAISafeSwizzle(pgRespCls, sRLv, NO, 'q', "", replRLv);
            if (actual) { origRLv = actual; DAILGLogHook(@"HTSLivePayGradeResponse_Data", @"level", YES, DAILGMethodDesc(pgRespCls, sRLv)); }
            else { imp_removeBlock(replRLv); }
        }
        SEL sRScore = NSSelectorFromString(@"score");
        Method mRScore = class_getInstanceMethod(pgRespCls, sRScore);
        if (mRScore) {
            __block IMP origRS = method_getImplementation(mRScore);
            IMP replRS = imp_implementationWithBlock(^long long(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) return MAX(100000LL, (long long)[DAIConfig shared].liveLocalWealthLevel * 100000LL);
                return origRS ? ((long long (*)(id, SEL))origRS)(selfObj, sRScore) : 0;
            });
            IMP actual = DAISafeSwizzle(pgRespCls, sRScore, NO, 'q', "", replRS);
            if (actual) { origRS = actual; DAILGLogHook(@"HTSLivePayGradeResponse_Data", @"score", YES, DAILGMethodDesc(pgRespCls, sRScore)); }
            else { imp_removeBlock(replRS); }
        }
        SEL sRDesc = NSSelectorFromString(@"gradeDescribe");
        Method mRDesc = class_getInstanceMethod(pgRespCls, sRDesc);
        if (mRDesc) {
            __block IMP origRD = method_getImplementation(mRDesc);
            IMP replRD = imp_implementationWithBlock(^id(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) return [NSString stringWithFormat:@"%ld级", (long)[DAIConfig shared].liveLocalWealthLevel];
                return origRD ? ((id (*)(id, SEL))origRD)(selfObj, sRDesc) : @"";
            });
            IMP actual = DAISafeSwizzle(pgRespCls, sRDesc, NO, '@', "", replRD);
            if (actual) { origRD = actual; DAILGLogHook(@"HTSLivePayGradeResponse_Data", @"gradeDescribe", YES, DAILGMethodDesc(pgRespCls, sRDesc)); }
            else { imp_removeBlock(replRD); }
        }
        for (NSString *hasKey in @[@"hasNewImIconWithLevel", @"hasNewLiveIcon"]) {
            SEL sH = NSSelectorFromString(hasKey);
            Method mH = class_getInstanceMethod(pgRespCls, sH);
            if (!mH) continue;
            __block IMP origH = method_getImplementation(mH);
            IMP replH = imp_implementationWithBlock(^BOOL(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) return YES;
                return origH ? ((BOOL (*)(id, SEL))origH)(selfObj, sH) : NO;
            });
            IMP actual = DAISafeSwizzle(pgRespCls, sH, NO, 'B', "", replH);
            if (actual) { origH = actual; DAILGLogHook(@"HTSLivePayGradeResponse_Data", hasKey, YES, DAILGMethodDesc(pgRespCls, sH)); }
            else { imp_removeBlock(replH); }
        }
        for (NSString *iconKey in @[@"newImIconWithLevel", @"newLiveIcon"]) {
            SEL sI = NSSelectorFromString(iconKey);
            Method mI = class_getInstanceMethod(pgRespCls, sI);
            if (!mI) continue;
            __block IMP origI = method_getImplementation(mI);
            IMP replI = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origI ? ((id (*)(id, SEL))origI)(selfObj, sI) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInPayGradeHook) {
                    gDAILGInPayGradeHook = YES;
                    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
                    id outImg = nil;
                    if (raw && [raw respondsToSelector:@selector(copyWithZone:)]) {
                        @try { outImg = [raw copy]; } @catch (NSException *e) { outImg = nil; }
                        if (outImg) DAILGPatchImageURLsForLevel(outImg, 0, lv);
                    }
                    if (!outImg) outImg = DAILGBuildWealthBadgeImageForLevel(lv);
                    gDAILGInPayGradeHook = NO;
                    if (outImg) return outImg;
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(pgRespCls, sI, NO, '@', "", replI);
            if (actual) { origI = actual; DAILGLogHook(@"HTSLivePayGradeResponse_Data", iconKey, YES, DAILGMethodDesc(pgRespCls, sI)); }
            else { imp_removeBlock(replI); }
        }
    }

    NSMutableArray<NSString *> *entMethods = [NSMutableArray array];
    for (NSString *honorClsName in @[@"IESLiveAioLinkPayGradeInfo", @"IESLivePrivilegeHonorLevelModel", @"IESLiveRevenueImpl.IESLivePayGradeEntranceViewModel", @"IESLivePayGradeEntranceController"]) {
        Class hCls = NSClassFromString(honorClsName);
        if (!hCls) continue;
        // Record concise method list for bottom-left entrance classes
        if ([honorClsName containsString:@"Entrance"] || [honorClsName containsString:@"AioLink"]) {
            NSMutableArray<NSString *> *ms = [NSMutableArray array];
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(hCls, &mc);
            for (unsigned int i = 0; i < mc && ms.count < 14; i++) {
                NSString *sn = NSStringFromSelector(method_getName(ml[i]));
                if (![sn hasPrefix:@"."] && ![sn hasPrefix:@"init"]) [ms addObject:sn];
            }
            if (ml) free(ml);
            if (ms.count > 0) [entMethods addObject:[NSString stringWithFormat:@"%@:[%@]", honorClsName, [ms componentsJoinedByString:@","]]];
        }
        for (NSString *lvKey in @[@"level", @"currentLevel", @"honorLevel", @"gradeLevel", @"payGradeLevel"]) {
            SEL sL = NSSelectorFromString(lvKey);
            Method mL = class_getInstanceMethod(hCls, sL);
            if (!mL) continue;
            __block IMP origL = method_getImplementation(mL);
            IMP replL = imp_implementationWithBlock(^long long(id selfObj) {
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    return (long long)[DAIConfig shared].liveLocalWealthLevel;
                }
                return origL ? ((long long (*)(id, SEL))origL)(selfObj, sL) : 0;
            });
            IMP actual = DAISafeSwizzle(hCls, sL, NO, 'q', "", replL);
            if (actual) { origL = actual; DAILGLogHook(honorClsName, lvKey, YES, DAILGMethodDesc(hCls, sL)); }
            else { imp_removeBlock(replL); }
        }
        for (NSString *pgKey in @[@"payGrade", @"userPayGrade"]) {
            SEL sP = NSSelectorFromString(pgKey);
            Method mP = class_getInstanceMethod(hCls, sP);
            if (!mP) continue;
            __block IMP origP = method_getImplementation(mP);
            IMP replP = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origP ? ((id (*)(id, SEL))origP)(selfObj, sP) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInPayGradeHook) {
                    gDAILGInPayGradeHook = YES;
                    id patched = DAILGBuildCustomPayGradeFromBase(raw);
                    gDAILGInPayGradeHook = NO;
                    if (patched) return patched;
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(hCls, sP, NO, '@', "", replP);
            if (actual) { origP = actual; DAILGLogHook(honorClsName, pgKey, YES, DAILGMethodDesc(hCls, sP)); }
            else { imp_removeBlock(replP); }
        }
        for (NSString *icKey in @[@"newImIconWithLevel", @"newLiveIcon", @"imIconWithLevel", @"liveIcon", @"gradeIcon", @"icon"]) {
            SEL sIc = NSSelectorFromString(icKey);
            Method mIc = class_getInstanceMethod(hCls, sIc);
            if (!mIc) continue;
            __block IMP origIc = method_getImplementation(mIc);
            IMP replIc = imp_implementationWithBlock(^id(id selfObj) {
                id raw = origIc ? ((id (*)(id, SEL))origIc)(selfObj, sIc) : nil;
                if ([DAILiveLocalGift isCurrentlyActive] && !gDAILGInPayGradeHook) {
                    gDAILGInPayGradeHook = YES;
                    NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
                    id outObj = raw;
                    if ([raw isKindOfClass:[NSString class]]) {
                        outObj = DAILGRewriteGradeURLString((NSString *)raw, 0, lv);
                    } else if (raw) {
                        DAILGPatchImageURLsForLevel(raw, 0, lv);
                    } else {
                        outObj = DAILGBuildWealthBadgeImageForLevel(lv);
                    }
                    gDAILGInPayGradeHook = NO;
                    return outObj;
                }
                return raw;
            });
            IMP actual = DAISafeSwizzle(hCls, sIc, NO, '@', "", replIc);
            if (actual) { origIc = actual; DAILGLogHook(honorClsName, icKey, YES, DAILGMethodDesc(hCls, sIc)); }
            else { imp_removeBlock(replIc); }
        }
    }
    if (entMethods.count > 0) {
        gEntranceMethodsSummary = [entMethods componentsJoinedByString:@" | "];
    }

    // 6b2b. Hook IESLivePayGradeEntranceController (controllerActived / controllerRefresh) to update bottom-left badge with Douyin's real Lv.xx PNG!
    Class entCtrlCls = NSClassFromString(@"IESLivePayGradeEntranceController");
    if (entCtrlCls) {
        for (NSString *entSelName in @[@"controllerActived", @"controllerRefresh"]) {
            SEL sEnt = NSSelectorFromString(entSelName);
            Method mEnt = class_getInstanceMethod(entCtrlCls, sEnt);
            if (!mEnt) continue;
            __block IMP origEnt = method_getImplementation(mEnt);
            IMP replEnt = imp_implementationWithBlock(^(id selfObj) {
                if (origEnt) ((void (*)(id, SEL))origEnt)(selfObj, sEnt);
                if ([DAILiveLocalGift isCurrentlyActive]) {
                    DAILGPatchPayGradeEntranceControllerUI(selfObj);
                    __weak id weakCtrl = selfObj;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (weakCtrl) DAILGPatchPayGradeEntranceControllerUI(weakCtrl);
                    });
                }
            });
            IMP actual = DAISafeSwizzle(entCtrlCls, sEnt, NO, 'v', "", replEnt);
            if (actual) { origEnt = actual; DAILGLogHook(@"IESLivePayGradeEntranceController", entSelName, YES, DAILGMethodDesc(entCtrlCls, sEnt)); }
            else { imp_removeBlock(replEnt); }
        }
    }

    // 6b3. Root-Level NSJSONSerialization + GPBMessage Deserialization Hooks (Strictly skips chat-send msg_id payloads!)
    Class jsonCls = [NSJSONSerialization class];
    if (jsonCls) {
        SEL sJson = @selector(JSONObjectWithData:options:error:);
        Method mJson = class_getClassMethod(jsonCls, sJson);
        if (mJson) {
            __block IMP origJson = method_getImplementation(mJson);
            IMP replJson = imp_implementationWithBlock(^id(id selfCls, NSData *data, NSJSONReadingOptions opts, NSError **err) {
                if (!tDAILGInJSONHook && [DAILiveLocalGift isCurrentlyActive] && [data isKindOfClass:[NSData class]]) {
                    const void *bytes = data.bytes;
                    NSUInteger len = data.length;
                    BOOL isChatSendPayload = (bytes && len >= 16 && len <= 4 * 1024 * 1024 &&
                                              memmem(bytes, len, "\"msg_id\"", 8) != NULL);
                    BOOL mightHaveGrade = (!isChatSendPayload && bytes && len >= 16 && len <= 4 * 1024 * 1024 &&
                                           (memmem(bytes, len, "pay_grade", 9) != NULL ||
                                            memmem(bytes, len, "grade_level", 11) != NULL ||
                                            memmem(bytes, len, "new_user_grade_level", 20) != NULL ||
                                            memmem(bytes, len, "honor_level", 11) != NULL ||
                                            memmem(bytes, len, "badge_image_list", 16) != NULL ||
                                            memmem(bytes, len, "public_area_badge", 17) != NULL));
                    if (mightHaveGrade) {
                        tDAILGInJSONHook = YES;
                        id parsed = origJson ? ((id (*)(id, SEL, NSData *, NSJSONReadingOptions, NSError **))origJson)(selfCls, sJson, data, opts | NSJSONReadingMutableContainers, err) : nil;
                        if (parsed) {
                            NSString *myUID = DAILGCachedMyUID();
                            NSInteger lv = [DAIConfig shared].liveLocalWealthLevel;
                            if (DAILGPatchLiveJSONObject(parsed, myUID, gCachedMySecUID ?: @"", gCachedMyNick ?: @"", lv, NO, NO, 0)) {
                                gJSONSelfPatchedCount++;
                            }
                        }
                        tDAILGInJSONHook = NO;
                        return parsed;
                    }
                }
                return origJson ? ((id (*)(id, SEL, NSData *, NSJSONReadingOptions, NSError **))origJson)(selfCls, sJson, data, opts, err) : nil;
            });
            IMP actual = DAISafeSwizzle(jsonCls, sJson, YES, '@', "@qp", replJson);
            if (actual) { origJson = actual; DAILGLogHook(@"NSJSONSerialization", @"JSONObjectWithData:options:error:", YES, @"(Live JSON根拦截)"); }
            else { imp_removeBlock(replJson); }
        }
    }

    Class gpbCls = NSClassFromString(@"GPBMessage");
    if (gpbCls) {
        SEL sParse1 = NSSelectorFromString(@"parseFromData:error:");
        Method mParse1 = class_getClassMethod(gpbCls, sParse1);
        if (mParse1) {
            __block IMP origP1 = method_getImplementation(mParse1);
            IMP replP1 = imp_implementationWithBlock(^id(id selfCls, NSData *data, NSError **err) {
                id obj = origP1 ? ((id (*)(id, SEL, NSData *, NSError **))origP1)(selfCls, sParse1, data, err) : nil;
                if (obj && !tDAILGInGPBHook && [DAILiveLocalGift isCurrentlyActive]) {
                    tDAILGInGPBHook = YES;
                    DAILGPatchParsedGPBMessage(obj);
                    tDAILGInGPBHook = NO;
                }
                return obj;
            });
            IMP actual = DAISafeSwizzle(gpbCls, sParse1, YES, '@', "@p", replP1);
            if (actual) { origP1 = actual; DAILGLogHook(@"GPBMessage", @"parseFromData:error:", YES, @"(Live PB根拦截)"); }
            else { imp_removeBlock(replP1); }
        }

        SEL sParse2 = NSSelectorFromString(@"parseFromData:extensionRegistry:error:");
        Method mParse2 = class_getClassMethod(gpbCls, sParse2);
        if (mParse2) {
            __block IMP origP2 = method_getImplementation(mParse2);
            IMP replP2 = imp_implementationWithBlock(^id(id selfCls, NSData *data, id reg, NSError **err) {
                id obj = origP2 ? ((id (*)(id, SEL, NSData *, id, NSError **))origP2)(selfCls, sParse2, data, reg, err) : nil;
                if (obj && !tDAILGInGPBHook && [DAILiveLocalGift isCurrentlyActive]) {
                    tDAILGInGPBHook = YES;
                    DAILGPatchParsedGPBMessage(obj);
                    tDAILGInGPBHook = NO;
                }
                return obj;
            });
            IMP actual = DAISafeSwizzle(gpbCls, sParse2, YES, '@', "@@p", replP2);
            if (actual) { origP2 = actual; DAILGLogHook(@"GPBMessage", @"parseFromData:extensionRegistry:error:", YES, @"(Live PB根拦截2)"); }
            else { imp_removeBlock(replP2); }
        }
    }

    // 6c. Capture IESLiveDynamicGiftStore / IESLiveBigGiftComboView giftAnimationRouter for big full-screen effect diagnostics & dispatch
    for (NSString *rHolderName in @[@"IESLiveDynamicGiftStore", @"IESLiveBigGiftComboView"]) {
        Class hCls = NSClassFromString(rHolderName);
        if (!hCls) continue;
        SEL sRouter = NSSelectorFromString(@"giftAnimationRouter");
        Method mRouter = class_getInstanceMethod(hCls, sRouter);
        if (!mRouter) continue;
        __block IMP origR = method_getImplementation(mRouter);
        IMP replR = imp_implementationWithBlock(^id(id selfObj) {
            id r = origR ? ((id (*)(id, SEL))origR)(selfObj, sRouter) : nil;
            if (r) {
                gActiveGiftAnimRouter = r;
                if (!gAnimRouterMethodsSummary) {
                    NSMutableArray *ms = [NSMutableArray array];
                    unsigned int mc = 0;
                    Method *ml = class_copyMethodList([r class], &mc);
                    for (unsigned int i = 0; i < mc && ms.count < 10; i++) {
                        NSString *sn = NSStringFromSelector(method_getName(ml[i]));
                        NSString *low = sn.lowercaseString;
                        if ([low containsString:@"play"] || [low containsString:@"gift"] || [low containsString:@"effect"] || [low containsString:@"dispatch"] || [low containsString:@"message"] || [low containsString:@"node"]) {
                            [ms addObject:sn];
                        }
                    }
                    if (ml) free(ml);
                    gAnimRouterMethodsSummary = [NSString stringWithFormat:@"%@: %@", NSStringFromClass([r class]), [ms componentsJoinedByString:@", "]];
                }
            }
            return r;
        });
        IMP actual = DAISafeSwizzle(hCls, sRouter, NO, '@', "", replR);
        if (actual) { origR = actual; DAILGLogHook(rHolderName, @"giftAnimationRouter", YES, @"@16@0:8"); }
        else { imp_removeBlock(replR); }
    }

    // 7. Suppress automatic GiftPanel close right after tapping Send (< 0.90s window; manual tap outside still closes!)
    unsigned int totalCls = 0;
    Class *allCls = objc_copyClassList(&totalCls);
    if (allCls) {
        NSMutableSet<NSString *> *hookedHideKeys = [NSMutableSet set];
        NSMutableArray<NSString *> *honorClsNames = [NSMutableArray array];
        NSArray<NSString *> *voidHideSels = @[@"hidePanel", @"hideGiftPanel", @"dismissGiftPanel", @"closeGiftPanel", @"hideGiftView", @"dismissPanel"];
        NSArray<NSString *> *boolHideSels = @[@"hidePanel:", @"hideGiftPanel:", @"hidePanelWithAnimated:", @"hideGiftPanelWithAnimated:", @"dismissPanelWithAnimated:"];
        NSUInteger hideHookCount = 0;
        for (unsigned int i = 0; i < totalCls; i++) {
            const char *rawName = class_getName(allCls[i]);
            if (!rawName) continue;
            if (honorClsNames.count < 10 &&
                (strstr(rawName, "PayGrade") || strstr(rawName, "HonorLevel") || strstr(rawName, "GradeBanner"))) {
                [honorClsNames addObject:[NSString stringWithUTF8String:rawName]];
            }
            if (hideHookCount >= 14) continue;
            if (strncmp(rawName, "IESLive", 7) != 0 && strncmp(rawName, "HTSLive", 7) != 0) continue;
            if (!strstr(rawName, "GiftPanel") && !strstr(rawName, "GiftModule") && !strstr(rawName, "GiveGift")) continue;
            Class c = allCls[i];
            NSString *cn = [NSString stringWithUTF8String:rawName];
            for (NSString *sn in voidHideSels) {
                SEL sel = NSSelectorFromString(sn);
                Method m = class_getInstanceMethod(c, sel);
                if (!m) continue;
                NSString *hk = [NSString stringWithFormat:@"%@|%@", cn, sn];
                if ([hookedHideKeys containsObject:hk]) continue;
                __block IMP origH = method_getImplementation(m);
                IMP replH = imp_implementationWithBlock(^(id selfObj) {
                    if ([DAILiveLocalGift isCurrentlyActive] && ([NSDate timeIntervalSinceReferenceDate] - gLastComboTime) < 0.90) {
                        return;
                    }
                    if (origH) ((void (*)(id, SEL))origH)(selfObj, sel);
                });
                IMP actual = DAISafeSwizzle(c, sel, NO, 'v', "", replH);
                if (actual) {
                    origH = actual;
                    [hookedHideKeys addObject:hk];
                    hideHookCount++;
                    DAILGLogHook(cn, sn, YES, @"(防送礼关栏)");
                } else {
                    imp_removeBlock(replH);
                }
            }
            for (NSString *sn in boolHideSels) {
                SEL sel = NSSelectorFromString(sn);
                Method m = class_getInstanceMethod(c, sel);
                if (!m) continue;
                NSString *hk = [NSString stringWithFormat:@"%@|%@", cn, sn];
                if ([hookedHideKeys containsObject:hk]) continue;
                __block IMP origH = method_getImplementation(m);
                IMP replH = imp_implementationWithBlock(^(id selfObj, BOOL anim) {
                    if ([DAILiveLocalGift isCurrentlyActive] && ([NSDate timeIntervalSinceReferenceDate] - gLastComboTime) < 0.90) {
                        return;
                    }
                    if (origH) ((void (*)(id, SEL, BOOL))origH)(selfObj, sel, anim);
                });
                IMP actual = DAISafeSwizzle(c, sel, NO, 'v', "B", replH);
                if (actual) {
                    origH = actual;
                    [hookedHideKeys addObject:hk];
                    hideHookCount++;
                    DAILGLogHook(cn, sn, YES, @"(防送礼关栏)");
                } else {
                    imp_removeBlock(replH);
                }
            }
        }
        free(allCls);
        if (honorClsNames.count > 0) {
            gHonorClassesSummary = [honorClsNames componentsJoinedByString:@", "];
        }
    }
}

#pragma mark - Rare Gift Vault Sub-Page

@interface DAILiveRareGiftVaultVC : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *items;
@end

@implementation DAILiveRareGiftVaultVC

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"稀有礼物捕获库";
    [DAITheme applyAmberStyleToViewController:self];
    [DAITheme applyAmberStyleToTableView:self.tableView];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"清空" style:UIBarButtonItemStylePlain target:self action:@selector(clearAll)];
    [self reloadVault];
}

- (void)reloadVault {
    DAILGInitCollectionsOnce();
    os_unfair_lock_lock(&gDAILiveGiftLock);
    self.items = [gCapturedRareGiftMeta mutableCopy] ?: [NSMutableArray array];
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    [self.tableView reloadData];
}

- (void)clearAll {
    os_unfair_lock_lock(&gDAILiveGiftLock);
    [gCapturedRareGiftMeta removeAllObjects];
    [gCapturedRareGiftStructs removeAllObjects];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kDAIRareGiftsPersistKey];
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    [self reloadVault];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return MAX(1, self.items.count); }

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"在直播间内看到他人送出的高价值/御龙/神秘/皮肤大礼时会自动收录于此。点按任意已收录礼物可在当前直播间免费重放特效（零扣真钻）。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [DAITheme cardBg];
    if (self.items.count == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"暂未捕获到稀有大礼";
        cell.textLabel.textColor = [DAITheme secondaryText];
        cell.detailTextLabel.text = @"开启本地刷礼物后进入直播间，看到他人送出 ≥1000 钻或稀有特效礼物将自动收藏";
        cell.detailTextLabel.textColor = [DAITheme secondaryText];
        cell.detailTextLabel.numberOfLines = 0;
        return cell;
    }
    NSDictionary *d = self.items[indexPath.row];
    cell.textLabel.text = [NSString stringWithFormat:@"🎁 %@（%@ 钻）", d[@"name"] ?: @"稀有礼物", DAILGFormatCommas([d[@"diamonds"] longLongValue])];
    cell.textLabel.textColor = [DAITheme primaryText];
    cell.textLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"ID: %@ · 捕获于 %@ · 点按免费重放", d[@"giftId"] ?: @"-", d[@"time"] ?: @""];
    cell.detailTextLabel.textColor = [DAITheme amberLightText];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.items.count == 0) return;
    NSDictionary *d = self.items[indexPath.row];
    long long gid = [d[@"giftId"] longLongValue];
    if (![DAILiveLocalGift isCurrentlyActive]) {
        DAILGShowLiveToast(@"请先开启「开启本地刷礼物」开关");
        return;
    }
    [self dismissViewControllerAnimated:YES completion:^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            DAILGDispatchLocalGift(nil, gid, 1, nil);
        });
    }];
}

@end

#pragma mark - Warm Amber Control Panel (直播间本地刷礼物)

@interface DAILiveGiftSettingsVC : UITableViewController
@end

@implementation DAILiveGiftSettingsVC

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"直播间本地刷礼物";
    [DAITheme applyAmberStyleToViewController:self];
    [DAITheme applyAmberStyleToTableView:self.tableView];
    [self refreshHeroCard];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshHeroCard];
    [self.tableView reloadData];
}

- (void)refreshHeroCard {
    DAIConfig *cfg = [DAIConfig shared];
    CGFloat w = MAX(320.0, self.view.bounds.size.width);
    UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 178.0)];
    wrap.backgroundColor = [UIColor clearColor];

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(16.0, 10.0, w - 32.0, 158.0)];
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    card.backgroundColor = [UIColor colorWithRed:0.13 green:0.11 blue:0.08 alpha:1.0];
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.55].CGColor;
    card.clipsToBounds = YES;
    [wrap addSubview:card];

    // Status Pills Row
    NSArray<NSString *> *pills = @[
        cfg.liveLocalGiftEnabled ? @"● 已开启 · 零扣钻" : @"○ 未开启",
        [NSString stringWithFormat:@"Lv.%ld", (long)cfg.liveLocalWealthLevel],
        cfg.liveLocalSyncRankEnabled ? @"榜一同步" : @"榜一关闭"
    ];
    CGFloat px = 14.0;
    for (NSUInteger i = 0; i < pills.count; i++) {
        UILabel *p = [[UILabel alloc] init];
        p.text = [NSString stringWithFormat:@"  %@  ", pills[i]];
        p.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        p.textColor = (i == 0 && cfg.liveLocalGiftEnabled) ? [DAITheme emeraldAccent] : [DAITheme amberLightText];
        p.backgroundColor = [DAITheme amberSoftBg];
        p.layer.cornerRadius = 10.0;
        p.layer.masksToBounds = YES;
        [p sizeToFit];
        p.frame = CGRectMake(px, 14.0, p.bounds.size.width + 6.0, 22.0);
        [card addSubview:p];
        px += p.bounds.size.width + 8.0;
    }

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 44.0, card.bounds.size.width - 32.0, 18.0)];
    sub.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    sub.text = @"本地虚拟钻石余额（仅本机显示 · 零扣真钻）";
    sub.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    sub.textColor = [DAITheme secondaryText];
    [card addSubview:sub];

    UILabel *bal = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 64.0, card.bounds.size.width - 32.0, 38.0)];
    bal.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    bal.text = [NSString stringWithFormat:@"%@ 钻", DAILGFormatCommas(cfg.liveLocalDiamondCurrent)];
    bal.font = [UIFont monospacedDigitSystemFontOfSize:28.0 weight:UIFontWeightBold];
    bal.textColor = [DAITheme primaryText];
    bal.adjustsFontSizeToFitWidth = YES;
    [card addSubview:bal];

    // 4 Quick Preset Buttons (+100万钻 / 设为999万 / Lv.68 / Lv.75)
    NSArray<NSString *> *btnTitles = @[@"+100万钻", @"设为 999万", @"Lv.68", @"Lv.75"];
    CGFloat btnGap = 8.0;
    CGFloat btnW = (card.bounds.size.width - 32.0 - btnGap * 3.0) / 4.0;
    for (NSInteger i = 0; i < 4; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(16.0 + i * (btnW + btnGap), 114.0, btnW, 30.0);
        b.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        [b setTitle:btnTitles[i] forState:UIControlStateNormal];
        [b setTitleColor:[DAITheme amberLightText] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        b.layer.cornerRadius = 9.0;
        b.layer.borderWidth = 0.6;
        b.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.35].CGColor;
        b.tag = 100 + i;
        [b addTarget:self action:@selector(quickPresetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
    }

    self.tableView.tableHeaderView = wrap;
}

- (void)quickPresetTapped:(UIButton *)sender {
    DAIConfig *cfg = [DAIConfig shared];
    if (sender.tag == 100) {
        cfg.liveLocalDiamondCurrent = MIN(999999999LL, cfg.liveLocalDiamondCurrent + 1000000LL);
        cfg.liveLocalDiamondConfigured = MAX(cfg.liveLocalDiamondConfigured, cfg.liveLocalDiamondCurrent);
    } else if (sender.tag == 101) {
        cfg.liveLocalDiamondConfigured = 9999999LL;
        cfg.liveLocalDiamondCurrent = 9999999LL;
    } else if (sender.tag == 102) {
        cfg.liveLocalWealthLevel = 68;
    } else if (sender.tag == 103) {
        cfg.liveLocalWealthLevel = 75;
    }
    [self refreshHeroCard];
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    cell.backgroundColor = [DAITheme cardBg];
    cell.tintColor = [DAITheme amberAccent];
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        UITableViewHeaderFooterView *hf = (UITableViewHeaderFooterView *)view;
        hf.textLabel.textColor = [DAITheme amberLightText];
        hf.textLabel.font = [UIFont boldSystemFontOfSize:12.5];
    }
}

- (void)tableView:(UITableView *)tableView willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        ((UITableViewHeaderFooterView *)view).textLabel.textColor = [DAITheme secondaryText];
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"神豪体验配置";
    if (section == 1) return @"本场状态";
    return @"诊断日志";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"开启后在抖音原生礼物面板点嘉年华等任意礼物即可在本机播放官方全屏特效、连击条与公屏消息，底层已硬锁阻断真实送礼请求，绝不扣除真实钻石；需真实送礼时关闭总开关即可。";
    if (section == 1) return @"重置后将清空当前直播间累计本地贡献，并将虚拟余额恢复为设定值。";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 5;
    if (section == 1) return 2;
    return 2;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    DAIConfig *cfg = [DAIConfig shared];
    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            c.textLabel.text = @"开启本地刷礼物";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = @"原生面板直接送礼，零扣真实钻石";
            c.detailTextLabel.textColor = [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"gift.fill" tint:[DAITheme amberAccent]];
            c.accessoryView = [DAITheme amberSwitchOn:(cfg.liveLocalGiftEnabled && cfg.hasAcceptedLiveGiftDisclaimer) target:self action:@selector(toggleEnable:)];
            return c;
        }
        if (indexPath.row == 1) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"自定义本地钻石数";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = [NSString stringWithFormat:@"%@ 钻", DAILGFormatCommas(cfg.liveLocalDiamondCurrent)];
            c.detailTextLabel.textColor = [DAITheme amberLightText];
            c.imageView.image = [DAITheme amberSymbol:@"diamond.fill" tint:[DAITheme amberAccent]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        if (indexPath.row == 2) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"公屏财富等级徽章";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = [NSString stringWithFormat:@"Lv.%ld", (long)cfg.liveLocalWealthLevel];
            c.detailTextLabel.textColor = [UIColor colorWithRed:0.68 green:0.56 blue:0.98 alpha:1.0];
            c.imageView.image = [DAITheme amberSymbol:@"crown.fill" tint:[UIColor colorWithRed:0.68 green:0.56 blue:0.98 alpha:1.0]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        if (indexPath.row == 3) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            c.textLabel.text = @"同步上「在线观众榜」";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = @"刷礼后同步更新右上角榜一与贡献值";
            c.detailTextLabel.textColor = [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"trophy.fill" tint:[DAITheme emeraldAccent]];
            c.accessoryView = [DAITheme amberSwitchOn:cfg.liveLocalSyncRankEnabled target:self action:@selector(toggleRank:)];
            return c;
        }
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        c.textLabel.text = @"神豪进场横幅与大礼播报";
        c.textLabel.textColor = [DAITheme primaryText];
        c.detailTextLabel.text = @"进房飘屏与大礼顶部广播（联动小丑模式）";
        c.detailTextLabel.textColor = [DAITheme secondaryText];
        c.imageView.image = [DAITheme amberSymbol:@"megaphone.fill" tint:[DAITheme amberAccent]];
        c.accessoryView = [DAITheme amberSwitchOn:cfg.liveLocalEnterBannerEnabled target:self action:@selector(toggleBanner:)];
        return c;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"神秘 / 稀有礼物捕获库";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个", (unsigned long)[DAILiveLocalGift capturedRareGiftCount]];
            c.detailTextLabel.textColor = [DAITheme amberLightText];
            c.imageView.image = [DAITheme amberSymbol:@"sparkles" tint:[UIColor colorWithRed:0.98 green:0.45 blue:0.65 alpha:1.0]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        c.textLabel.text = @"重置本场贡献与余额";
        c.textLabel.textColor = [DAITheme primaryText];
        c.detailTextLabel.text = @"重置";
        c.detailTextLabel.textColor = [DAITheme coralDanger];
        c.imageView.image = [DAITheme amberSymbol:@"arrow.counterclockwise.circle.fill" tint:[DAITheme coralDanger]];
        return c;
    }

    if (indexPath.row == 0) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.textLabel.text = @"立即在当前直播间触发进场横幅";
        c.textLabel.textColor = [DAITheme amberLightText];
        c.imageView.image = [DAITheme amberSymbol:@"paperplane.fill" tint:[DAITheme amberAccent]];
        return c;
    }
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = @"🔍 查看 40.6.0 直播刷礼挂载状态与日志";
    c.textLabel.textColor = [DAITheme emeraldAccent];
    c.imageView.image = [DAITheme amberSymbol:@"checkmark.seal.fill" tint:[DAITheme emeraldAccent]];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)toggleEnable:(UISwitch *)sw {
    if (sw.on && ![DAIConfig shared].hasAcceptedLiveGiftDisclaimer) {
        [sw setOn:NO animated:YES];
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"🎁 本地刷礼物 · 免责确认"
                                                                    message:@"本功能仅在本机直播间界面本地渲染礼物特效、连击条、等级徽章与观众榜，绝不扣真实钻石、不向服务器发送真实送礼请求。\n\n严禁利用截图或录屏冒充消费、欺骗主播或他人；一切使用后果由使用者本人承担。"
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [al addAction:[UIAlertAction actionWithTitle:@"我已知晓并开启" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [DAIConfig shared].hasAcceptedLiveGiftDisclaimer = YES;
            [DAIConfig shared].liveLocalGiftEnabled = YES;
            [DAILiveLocalGift installIfEnabled];
            [self refreshHeroCard];
            [self.tableView reloadData];
        }]];
        [self presentViewController:al animated:YES completion:nil];
        return;
    }
    [DAIConfig shared].liveLocalGiftEnabled = sw.on;
    if (sw.on) [DAILiveLocalGift installIfEnabled];
    [self refreshHeroCard];
}

- (void)toggleRank:(UISwitch *)sw { [DAIConfig shared].liveLocalSyncRankEnabled = sw.on; [self refreshHeroCard]; }
- (void)toggleBanner:(UISwitch *)sw { [DAIConfig shared].liveLocalEnterBannerEnabled = sw.on; }

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    DAIConfig *cfg = [DAIConfig shared];

    if (indexPath.section == 0 && indexPath.row == 1) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"自定义本地钻石数" message:@"仅本机显示，零扣真钻（0 ~ 999,999,999）" preferredStyle:UIAlertControllerStyleAlert];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.keyboardType = UIKeyboardTypeNumberPad;
            tf.text = [NSString stringWithFormat:@"%lld", cfg.liveLocalDiamondCurrent];
        }];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [al addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            long long v = [al.textFields.firstObject.text longLongValue];
            cfg.liveLocalDiamondConfigured = v;
            cfg.liveLocalDiamondCurrent = v;
            [self refreshHeroCard];
            [self.tableView reloadData];
        }]];
        [self presentViewController:al animated:YES completion:nil];
        return;
    }

    if (indexPath.section == 0 && indexPath.row == 2) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"公屏财富等级徽章" message:@"输入本机显示的财富等级（1 ~ 75）" preferredStyle:UIAlertControllerStyleAlert];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.keyboardType = UIKeyboardTypeNumberPad;
            tf.text = [NSString stringWithFormat:@"%ld", (long)cfg.liveLocalWealthLevel];
        }];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [al addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSInteger lv = [al.textFields.firstObject.text integerValue];
            cfg.liveLocalWealthLevel = lv;
            [self refreshHeroCard];
            [self.tableView reloadData];
        }]];
        [self presentViewController:al animated:YES completion:nil];
        return;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            [self.navigationController pushViewController:[[DAILiveRareGiftVaultVC alloc] init] animated:YES];
        } else {
            [DAILiveLocalGift resetSessionContributionAndBalance];
            [self refreshHeroCard];
            [self.tableView reloadData];
            DAILGShowLiveToast(@"已重置本场贡献与虚拟钻石余额");
        }
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            [self dismissViewControllerAnimated:YES completion:^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [DAILiveLocalGift triggerLocalEnterBannerNow];
                });
            }];
        } else {
            NSString *rep = [DAILiveLocalGift hookDiagnosticReport];
            UIAlertController *al = [UIAlertController alertControllerWithTitle:@"直播本地刷礼 40.6.0 诊断" message:rep preferredStyle:UIAlertControllerStyleAlert];
            [al addAction:[UIAlertAction actionWithTitle:@"复制日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                [UIPasteboard generalPasteboard].string = rep;
            }]];
            [al addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:al animated:YES completion:nil];
        }
    }
}

@end

#pragma mark - Public API

@implementation DAILiveLocalGift

+ (void)installIfEnabled {
    if (![DAIConfig shared].liveLocalGiftEnabled || ![DAIConfig shared].hasAcceptedLiveGiftDisclaimer) return;
    if (gDAILiveGiftInstalled) return;
    gDAILiveGiftInstalled = YES;
    gDAILiveGiftHookLogs = [NSMutableArray array];
    DAILGInitCollectionsOnce();
    DAILGInstallVerifiedHooks();
}

+ (BOOL)isCurrentlyActive {
    return [DAIConfig shared].liveLocalGiftEnabled && [DAIConfig shared].hasAcceptedLiveGiftDisclaimer;
}

+ (NSString *)summaryTextForCurrentConfig {
    if (![self isCurrentlyActive]) return @"零扣真钻 · 官方全屏特效 / 等级 / 榜一同步";
    return [NSString stringWithFormat:@"已开启 · %@钻 · Lv.%ld",
            DAILGFormatCommas([DAIConfig shared].liveLocalDiamondCurrent),
            (long)[DAIConfig shared].liveLocalWealthLevel];
}

+ (NSUInteger)capturedRareGiftCount {
    DAILGInitCollectionsOnce();
    os_unfair_lock_lock(&gDAILiveGiftLock);
    NSUInteger c = gCapturedRareGiftMeta.count;
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    return c;
}

+ (long long)currentSessionContribution {
    os_unfair_lock_lock(&gDAILiveGiftLock);
    long long v = gSessionContribution;
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    return v;
}

+ (void)resetSessionContributionAndBalance {
    os_unfair_lock_lock(&gDAILiveGiftLock);
    gSessionContribution = 0;
    gCurrentComboCount = 0;
    gLastComboGiftID = nil;
    os_unfair_lock_unlock(&gDAILiveGiftLock);
    [DAIConfig shared].liveLocalDiamondCurrent = [DAIConfig shared].liveLocalDiamondConfigured;
}

+ (void)triggerLocalEnterBannerNow {
    if (![self isCurrentlyActive]) {
        DAILGShowLiveToast(@"请先开启「开启本地刷礼物」开关");
        return;
    }
    DAILGDispatchLocalEnterBanner();
    DAILGShowLiveToast([NSString stringWithFormat:@"📣 已触发 Lv.%ld 进场横幅（%@）", (long)[DAIConfig shared].liveLocalWealthLevel, DAILGEffectiveDisplayNickname()]);
}

+ (NSString *)hookDiagnosticReport {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"虎渐渐抖音助手 v%@ · 直播本地刷礼自检\n", [DAIConfig pluginVersion]];
    [out appendString:@"====================================\n"];
    [out appendFormat:@"开关状态：%@\n", [self isCurrentlyActive] ? @"已开启（真实扣钻已硬锁拦截）" : @"未开启"];
    [out appendFormat:@"直播间分发器：%@\n", gActiveLiveDispatcher ? NSStringFromClass([gActiveLiveDispatcher class]) : @"尚未进入直播间"];
    [out appendFormat:@"本场累计贡献：%lld 钻 · 本地送出 %lu 次\n", [self currentSessionContribution], (unsigned long)gLocalGiftsSentCount];
    [out appendFormat:@"硬锁阻断真实送礼：%lu 次 · 捕获稀有礼物：%lu 个\n", (unsigned long)gRealBillingBlockedCount, (unsigned long)[self capturedRareGiftCount]];
    NSString *myUidNow = DAILGCachedMyUID();
    NSString *uidTail = myUidNow.length > 4 ? [NSString stringWithFormat:@"***%@", [myUidNow substringFromIndex:myUidNow.length - 4]] : (myUidNow.length > 0 ? myUidNow : @"未获取");
    [out appendFormat:@"本人识别：%@ (%@) · JSON改写:%lu · PB改写:%lu · User命中:%lu\n",
     gCachedMyNick ?: @"未知", uidTail,
     (unsigned long)gJSONSelfPatchedCount,
     (unsigned long)gGPBSelfPatchedCount,
     (unsigned long)gLiveUserSelfMatchCount];
    [out appendFormat:@"徽章模板：PayGrade Lv.%ld / BadgeImg Lv.%ld · 榜一模板：%@ · VIP进场模板：%@\n",
     (long)gHarvestedHighPayGradeLevel,
     (long)gHarvestedWealthBadgeLevel,
     gLastRoomUserSeqMsgTemplate ? NSStringFromClass([gLastRoomUserSeqMsgTemplate class]) : @"待捕获",
     gLastVipMemberMsgTemplate ? @"已捕获" : @"待捕获"];
    if (gHarvestedPayGradeIconURLSample.length > 0) {
        [out appendFormat:@"徽章图标样本：%@\n", gHarvestedPayGradeIconURLSample];
    }
    if (gPayGradeImagePropNames.count > 0) {
        [out appendFormat:@"PayGrade图像字段：%@\n", [gPayGradeImagePropNames componentsJoinedByString:@", "]];
    }
    if (gUserBadgePropsSummary.length > 0) {
        [out appendFormat:@"User徽章字段：%@\n", gUserBadgePropsSummary];
    }
    if (gHonorClassesSummary.length > 0) {
        [out appendFormat:@"等级相关类：%@\n", gHonorClassesSummary];
    }
    if (gEntranceVMPropsSummary.length > 0) {
        [out appendFormat:@"等级VM字段：%@\n", gEntranceVMPropsSummary];
    }
    if (gPublicAreaBadgePropNames.count > 0) {
        [out appendFormat:@"PublicBadge字段：%@\n", [gPublicAreaBadgePropNames componentsJoinedByString:@", "]];
    }
    if (gBadgeMapClassName.length > 0 || gDSLBadgePropsSummary.length > 0) {
        [out appendFormat:@"BadgeMap类：%@ · DSL徽章：%@\n", gBadgeMapClassName ?: @"无", gDSLBadgePropsSummary ?: @"无"];
    }
    if (gEntranceMethodsSummary.length > 0) {
        [out appendFormat:@"左下角入口方法：%@\n", gEntranceMethodsSummary];
    }
    if (gEntrancePatchStatus.length > 0) {
        [out appendFormat:@"左下角入口替换：%@\n", gEntrancePatchStatus];
    }
    if (gAnimRouterMethodsSummary.length > 0) {
        [out appendFormat:@"特效路由器：%@\n", gAnimRouterMethodsSummary];
    }
    [out appendFormat:@"最近送礼参数类：%@ · 派发详情：%@\n", gLastTappedGiftArgClass ?: @"无", gLastDispatchedGiftSummary ?: @"无"];
    [out appendFormat:@"真实礼物样本：%@\n", gLastRealGiftSampleDesc ?: @"本场暂无他人送礼"];
    if (gSeenLiveMsgClasses.count > 0) {
        [out appendFormat:@"已见直播消息类：%@\n", [[gSeenLiveMsgClasses allObjects] componentsJoinedByString:@", "]];
    }
    [out appendFormat:@"已挂载 40.6.0 节点 (%lu 项)：\n", (unsigned long)gDAILiveGiftHookLogs.count];
    for (NSString *line in gDAILiveGiftHookLogs) {
        [out appendFormat:@"%@\n", line];
    }
    return out;
}

+ (UIViewController *)createSettingsViewController {
    return [[DAILiveGiftSettingsVC alloc] init];
}

@end
