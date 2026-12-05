#import "DAIAutoSpark.h"
#import "DAIConfig.h"
#import "DAITheme.h"
#import "DAIVideoExtractor.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <string.h>

#pragma mark - Storage Keys & Models

static NSString * const kDAISparkTargetsStoreKey = @"dai_v104_spark_targets_by_uid";
static NSString * const kDAISparkSentLedgerKey   = @"dai_v104_spark_sent_ledger";

@interface DAISparkFriend : NSObject
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *secUid;
@property (nonatomic, copy) NSString *nickname;
@property (nonatomic, copy) NSString *avatarURL;
@property (nonatomic, assign) BOOL selected;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)d;
@end

@implementation DAISparkFriend
- (NSDictionary *)toDictionary {
    return @{
        @"uid": self.uid ?: @"",
        @"secUid": self.secUid ?: @"",
        @"nickname": self.nickname ?: @"",
        @"avatarURL": self.avatarURL ?: @""
    };
}
+ (nullable instancetype)fromDictionary:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    NSString *u = [d[@"uid"] isKindOfClass:[NSString class]] ? d[@"uid"] : @"";
    if (u.length == 0) return nil;
    DAISparkFriend *f = [[DAISparkFriend alloc] init];
    f.uid = u;
    f.secUid = [d[@"secUid"] isKindOfClass:[NSString class]] ? d[@"secUid"] : @"";
    f.nickname = ([d[@"nickname"] isKindOfClass:[NSString class]] && [d[@"nickname"] length] > 0) ? d[@"nickname"] : u;
    f.avatarURL = [d[@"avatarURL"] isKindOfClass:[NSString class]] ? d[@"avatarURL"] : @"";
    f.selected = YES;
    return f;
}
@end

#pragma mark - Runtime State

static os_unfair_lock gSparkLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSDictionary *> *gSparkToastQueue = nil;
static BOOL gSparkToastShowing = NO;
static __weak UIView *gActiveSparkToastView = nil;
static BOOL gSparkBatchRunning = NO;
static NSTimeInterval gLastAutoCheckTime = 0;
static NSMutableArray<NSString *> *gSparkSendTraces = nil;
static NSString *gSparkIMClassProbeSummary = nil;

static void DAISparkInitOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gSparkToastQueue = [NSMutableArray array];
        gSparkSendTraces = [NSMutableArray array];
    });
}

static void DAISparkRecordTrace(NSString *line) {
    if (line.length == 0) return;
    DAISparkInitOnce();
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *entry = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], line];
    os_unfair_lock_lock(&gSparkLock);
    [gSparkSendTraces insertObject:entry atIndex:0];
    while (gSparkSendTraces.count > 18) [gSparkSendTraces removeLastObject];
    os_unfair_lock_unlock(&gSparkLock);
}

#pragma mark - Safe KVC & Login User Helpers (Verified 40.6.0)

static id DAISparkKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static void DAISparkSafeSet(id obj, NSString *key, id value) {
    if (!obj || key.length == 0 || !value) return;
    NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
    if (![obj respondsToSelector:NSSelectorFromString(setter)]) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {}
}

static NSString *DAISparkStr(id v) {
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}

static NSString *DAISparkExtractAvatarURL(id obj) {
    if (!obj) return @"";
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj hasPrefix:@"http"] ? obj : @"";
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSArray *list = obj[@"url_list"];
        if ([list isKindOfClass:[NSArray class]] && list.count > 0 && [list.firstObject isKindOfClass:[NSString class]]) {
            return list.firstObject;
        }
    }
    for (NSString *k in @[@"originURLList", @"URLList", @"urlList"]) {
        id list = DAISparkKVC(obj, k);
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

static UIViewController *DAISparkFindHomeVC(UIViewController *vc) {
    if (!vc) return nil;
    NSString *cn = NSStringFromClass([vc class]);
    if ([cn containsString:@"UserHomeViewController"]) return vc;
    if ([vc isKindOfClass:[UITabBarController class]]) {
        for (UIViewController *c in [(UITabBarController *)vc viewControllers]) {
            UIViewController *hit = DAISparkFindHomeVC(c);
            if (hit) return hit;
        }
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *c in [(UINavigationController *)vc viewControllers]) {
            UIViewController *hit = DAISparkFindHomeVC(c);
            if (hit) return hit;
        }
    }
    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *hit = DAISparkFindHomeVC(c);
        if (hit) return hit;
    }
    return nil;
}

static id DAISparkCurrentLoginUser(void) {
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
                id u = DAISparkKVC(inst, us);
                if (u && DAISparkStr(DAISparkKVC(u, @"userID")).length > 0) return u;
            }
        }
    }
    UIWindow *win = [DAIVideoExtractor activeKeyWindow];
    UIViewController *homeVC = DAISparkFindHomeVC(win.rootViewController);
    if (homeVC) {
        for (NSString *k in @[@"user", @"userModel", @"userForTabVC"]) {
            id u = DAISparkKVC(homeVC, k);
            if (u && DAISparkStr(DAISparkKVC(u, @"userID")).length > 0) return u;
        }
    }
    return nil;
}

static NSString *DAISparkCurrentMyUID(void) {
    return DAISparkStr(DAISparkKVC(DAISparkCurrentLoginUser(), @"userID"));
}

static NSString *DAISparkCurrentMySecUID(void) {
    return DAISparkStr(DAISparkKVC(DAISparkCurrentLoginUser(), @"secUserID"));
}

static NSString *DAISparkTodayDateKey(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd";
    return [df stringFromDate:[NSDate date]];
}

static NSString *DAISparkNowHHMM(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm";
    return [df stringFromDate:[NSDate date]];
}

static NSString *DAISparkFormatMinute(NSInteger totalMinutes) {
    NSInteger m = MAX(0, MIN(1439, totalMinutes));
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)(m / 60), (long)(m % 60)];
}

static NSString *DAISparkWindowDisplayText(void) {
    DAIConfig *cfg = [DAIConfig shared];
    if (!cfg.autoSparkTimeWindowEnabled) return @"全天允许";
    return [NSString stringWithFormat:@"%@ - %@",
            DAISparkFormatMinute(cfg.autoSparkStartMinute),
            DAISparkFormatMinute(cfg.autoSparkEndMinute)];
}

static BOOL DAISparkIsNowInsideAllowedWindow(void) {
    DAIConfig *cfg = [DAIConfig shared];
    if (!cfg.autoSparkTimeWindowEnabled) return YES;
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *comps = [cal components:(NSCalendarUnitHour | NSCalendarUnitMinute) fromDate:[NSDate date]];
    NSInteger nowMin = comps.hour * 60 + comps.minute;
    NSInteger startMin = cfg.autoSparkStartMinute;
    NSInteger endMin = cfg.autoSparkEndMinute;
    if (startMin <= endMin) {
        return (nowMin >= startMin && nowMin <= endMin);
    }
    // Overnight window (e.g., 22:00 - 02:00)
    return (nowMin >= startMin || nowMin <= endMin);
}

#pragma mark - Per-Account Selected Targets & Daily Ledger Persistence

static NSArray<DAISparkFriend *> *DAISparkLoadTargetsForUID(NSString *myUID) {
    NSString *acct = myUID.length > 0 ? myUID : @"default";
    NSDictionary *all = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kDAISparkTargetsStoreKey];
    NSArray *raw = [all[acct] isKindOfClass:[NSArray class]] ? all[acct] : @[];
    NSMutableArray<DAISparkFriend *> *out = [NSMutableArray array];
    for (id item in raw) {
        DAISparkFriend *f = [DAISparkFriend fromDictionary:item];
        if (f) [out addObject:f];
    }
    return out;
}

static void DAISparkSaveTargetsForUID(NSString *myUID, NSArray<DAISparkFriend *> *targets) {
    NSString *acct = myUID.length > 0 ? myUID : @"default";
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *all = [[ud dictionaryForKey:kDAISparkTargetsStoreKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableArray *arr = [NSMutableArray array];
    for (DAISparkFriend *f in targets) {
        if (f.uid.length > 0) [arr addObject:[f toDictionary]];
    }
    all[acct] = arr;
    [ud setObject:all forKey:kDAISparkTargetsStoreKey];
    [ud synchronize];
}

static NSDictionary<NSString *, NSString *> *DAISparkLoadTodaySentMap(NSString *myUID) {
    NSString *acct = myUID.length > 0 ? myUID : @"default";
    NSString *key = [NSString stringWithFormat:@"%@|%@", acct, DAISparkTodayDateKey()];
    NSDictionary *ledger = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kDAISparkSentLedgerKey];
    NSDictionary *dayMap = [ledger[key] isKindOfClass:[NSDictionary class]] ? ledger[key] : @{};
    return dayMap;
}

static void DAISparkMarkTargetSentToday(NSString *myUID, NSString *targetUID) {
    if (targetUID.length == 0) return;
    NSString *acct = myUID.length > 0 ? myUID : @"default";
    NSString *today = DAISparkTodayDateKey();
    NSString *key = [NSString stringWithFormat:@"%@|%@", acct, today];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *ledger = [[ud dictionaryForKey:kDAISparkSentLedgerKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    // Prune stale days if ledger grows beyond 14 entries
    if (ledger.count > 14) {
        NSArray *keys = [ledger.allKeys sortedArrayUsingSelector:@selector(compare:)];
        while (keys.count > 10 && ledger.count > 10) {
            NSString *oldest = keys.firstObject;
            if (![oldest isEqualToString:key]) [ledger removeObjectForKey:oldest];
            keys = [keys subarrayWithRange:NSMakeRange(1, keys.count - 1)];
        }
    }
    NSMutableDictionary *dayMap = [ledger[key] isKindOfClass:[NSDictionary class]]
        ? [ledger[key] mutableCopy] : [NSMutableDictionary dictionary];
    dayMap[targetUID] = DAISparkNowHHMM();
    ledger[key] = dayMap;
    [ud setObject:ledger forKey:kDAISparkSentLedgerKey];
    [ud synchronize];
}

static void DAISparkResetTodaySentForUID(NSString *myUID) {
    NSString *acct = myUID.length > 0 ? myUID : @"default";
    NSString *key = [NSString stringWithFormat:@"%@|%@", acct, DAISparkTodayDateKey()];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *ledger = [[ud dictionaryForKey:kDAISparkSentLedgerKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    [ledger removeObjectForKey:key];
    [ud setObject:ledger forKey:kDAISparkSentLedgerKey];
    [ud synchronize];
}

#pragma mark - Strictly Sequential Non-Overlapping Top Toast Banner Queue

static void DAISparkPumpToastQueue(void);

static void DAISparkDismissCurrentToast(UIView *banner) {
    if (!banner || banner.tag == 99) return;
    banner.tag = 99; // marking dismissing
    [UIView animateWithDuration:0.20 animations:^{
        banner.alpha = 0.0;
        banner.transform = CGAffineTransformMakeTranslation(0, -18.0);
    } completion:^(BOOL finished) {
        [banner removeFromSuperview];
        if (gActiveSparkToastView == banner) gActiveSparkToastView = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            gSparkToastShowing = NO;
            DAISparkPumpToastQueue();
        });
    }];
}

static void DAISparkPumpToastQueue(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        DAISparkInitOnce();
        if (gSparkToastShowing || gSparkToastQueue.count == 0) return;

        NSDictionary *item = gSparkToastQueue.firstObject;
        [gSparkToastQueue removeObjectAtIndex:0];

        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (!win) {
            gSparkToastShowing = NO;
            return;
        }

        gSparkToastShowing = YES;
        NSString *text = item[@"text"] ?: @"";
        UIColor *accent = item[@"accent"] ?: [DAITheme amberAccent];
        NSTimeInterval dur = [item[@"duration"] doubleValue];
        if (dur < 1.2) dur = 1.9;

        CGFloat maxW = MIN(win.bounds.size.width - 36.0, 340.0);
        UIView *banner = [[UIView alloc] init];
        banner.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.13 alpha:0.95];
        banner.layer.cornerRadius = 15.0;
        banner.layer.borderWidth = 1.0;
        banner.layer.borderColor = [accent colorWithAlphaComponent:0.65].CGColor;
        banner.layer.shadowColor = [UIColor blackColor].CGColor;
        banner.layer.shadowOpacity = 0.36;
        banner.layer.shadowOffset = CGSizeMake(0, 6);
        banner.layer.shadowRadius = 14.0;
        banner.userInteractionEnabled = YES;

        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = text;
        lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        lbl.textColor = [DAITheme primaryText];
        lbl.numberOfLines = 2;
        lbl.textAlignment = NSTextAlignmentCenter;
        CGSize sz = [lbl sizeThatFits:CGSizeMake(maxW - 28.0, 48.0)];
        CGFloat bw = MAX(148.0, MIN(maxW, sz.width + 28.0));
        CGFloat bh = MAX(36.0, sz.height + 16.0);
        CGFloat topY = MAX(24.0, win.safeAreaInsets.top) + 8.0;

        banner.frame = CGRectMake(floor((win.bounds.size.width - bw) * 0.5), topY, bw, bh);
        lbl.frame = CGRectMake(14.0, 8.0, bw - 28.0, bh - 16.0);
        [banner addSubview:lbl];

        banner.alpha = 0.0;
        banner.transform = CGAffineTransformMakeTranslation(0, -18.0);
        [win addSubview:banner];
        [win bringSubviewToFront:banner];
        gActiveSparkToastView = banner;

        [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.6 options:0 animations:^{
            banner.alpha = 1.0;
            banner.transform = CGAffineTransformIdentity;
        } completion:nil];

        __weak UIView *weakBanner = banner;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            DAISparkDismissCurrentToast(weakBanner);
        });
    });
}

static void DAISparkEnqueueToast(NSString *text, UIColor * _Nullable accent, NSTimeInterval duration) {
    if (text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        DAISparkInitOnce();
        [gSparkToastQueue addObject:@{
            @"text": text,
            @"accent": accent ?: [DAITheme amberAccent],
            @"duration": @(duration)
        }];
        DAISparkPumpToastQueue();
    });
}

#pragma mark - 40.6.0 Native IM Runtime Discovery & Multi-Strategy Sender

static NSString *DAISparkConversationID(NSString *myUID, NSString *targetUID) {
    if (myUID.length == 0 || targetUID.length == 0) return @"";
    long long a = myUID.longLongValue;
    long long b = targetUID.longLongValue;
    NSString *lo = (a > 0 && b > 0) ? ((a <= b) ? myUID : targetUID) : (([myUID compare:targetUID] <= 0) ? myUID : targetUID);
    NSString *hi = (a > 0 && b > 0) ? ((a <= b) ? targetUID : myUID) : (([myUID compare:targetUID] <= 0) ? targetUID : myUID);
    return [NSString stringWithFormat:@"0:1:%@:%@", lo, hi];
}

static id DAISparkResolveSingleton(Class cls) {
    if (!cls) return nil;
    for (NSString *sn in @[@"sharedInstance", @"sharedManager", @"sharedService", @"defaultManager", @"defaultService", @"sharedSender", @"shared"]) {
        SEL s = NSSelectorFromString(sn);
        if ([cls respondsToSelector:s]) {
            @try {
                id obj = ((id (*)(id, SEL))objc_msgSend)(cls, s);
                if (obj) return obj;
            } @catch (NSException *e) {}
        }
    }
    return nil;
}

static void DAISparkProbeIMClassesOnce(void) {
    if (gSparkIMClassProbeSummary) return;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    unsigned int total = 0;
    Class *all = objc_copyClassList(&total);
    if (all) {
        for (unsigned int i = 0; i < total && lines.count < 28; i++) {
            const char *raw = class_getName(all[i]);
            if (!raw) continue;
            if (strncmp(raw, "AWEIM", 5) != 0 && strncmp(raw, "IESIM", 5) != 0 && strncmp(raw, "TIMXO", 5) != 0 && strncmp(raw, "TIMX", 4) != 0) continue;
            BOOL interesting = (strstr(raw, "SendMessage") != NULL ||
                                strstr(raw, "MessageSender") != NULL ||
                                strstr(raw, "Conversation") != NULL ||
                                strstr(raw, "TextMessage") != NULL ||
                                strstr(raw, "ShareImpl") != NULL ||
                                strstr(raw, "MessageService") != NULL);
            if (!interesting) continue;
            Class c = all[i];
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(c, &mc);
            NSMutableArray<NSString *> *sels = [NSMutableArray array];
            for (unsigned int j = 0; j < mc && sels.count < 4; j++) {
                NSString *sn = NSStringFromSelector(method_getName(ml[j]));
                NSString *low = sn.lowercaseString;
                if ([low containsString:@"sendmessage"] || [low containsString:@"sendtext"] || [low containsString:@"conversationwithidentifier"]) {
                    const char *enc = method_getTypeEncoding(ml[j]);
                    [sels addObject:[NSString stringWithFormat:@"%@(%s)", sn, enc ?: "?"]];
                }
            }
            if (ml) free(ml);
            if (sels.count > 0) {
                [lines addObject:[NSString stringWithFormat:@"%s: %@", raw, [sels componentsJoinedByString:@", "]]];
            }
        }
        free(all);
    }
    gSparkIMClassProbeSummary = lines.count > 0 ? [lines componentsJoinedByString:@"\n"] : @"(暂未探测到 IM 发送类)";
}

static id DAISparkObtainNativeConversation(NSString *convID, NSString *targetUID, NSString * _Nullable secUid) {
    if (convID.length == 0) return nil;
    // 1. Class factory methods on TIMXOConversation / IESIMConversation / TIMXConversation
    for (NSString *cn in @[@"TIMXOConversation", @"IESIMConversation", @"TIMXConversation", @"AWEIMConversation"]) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        SEL s1 = NSSelectorFromString(@"conversationWithIdentifier:");
        if ([cls respondsToSelector:s1]) {
            @try {
                id conv = ((id (*)(id, SEL, id))objc_msgSend)(cls, s1, convID);
                if (conv) return conv;
            } @catch (NSException *e) {}
        }
        SEL s2 = NSSelectorFromString(@"conversationWithIdentifier:inInbox:");
        if ([cls respondsToSelector:s2]) {
            @try {
                id conv = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)(cls, s2, convID, 0);
                if (conv) return conv;
            } @catch (NSException *e) {}
        }
    }
    // 2. Singleton conversation managers
    for (NSString *mgrName in @[@"TIMXOConversationManager", @"IESIMConversationDataManager", @"AWEIMConversationManager", @"IESIMConversationService"]) {
        id mgr = DAISparkResolveSingleton(NSClassFromString(mgrName));
        if (!mgr) continue;
        for (NSString *sn in @[@"conversationWithIdentifier:", @"conversationWithID:", @"conversationWithOtherUserID:"]) {
            SEL s = NSSelectorFromString(sn);
            if ([mgr respondsToSelector:s]) {
                NSString *arg = [sn containsString:@"OtherUser"] ? targetUID : convID;
                @try {
                    id conv = ((id (*)(id, SEL, id))objc_msgSend)(mgr, s, arg);
                    if (conv) return conv;
                } @catch (NSException *e) {}
            }
        }
    }
    return nil;
}

static id DAISparkBuildAWEIMTextMessage(NSString *text, NSString *targetUID, NSString *secUid, NSString *convID) {
    Class txtCls = NSClassFromString(@"AWEIMTextMessage");
    if (!txtCls) return nil;
    id msg = nil;
    NSDictionary *cDict = @{@"text": text ?: @"🔥", @"aweType": @(700)};
    SEL initDict = NSSelectorFromString(@"initWithContentDict:");
    if ([txtCls instancesRespondToSelector:initDict]) {
        @try { msg = ((id (*)(id, SEL, id))objc_msgSend)([txtCls alloc], initDict, cDict); } @catch (NSException *e) { msg = nil; }
    }
    if (!msg) {
        @try { msg = [[txtCls alloc] init]; } @catch (NSException *e) { msg = nil; }
    }
    if (!msg) return nil;
    DAISparkSafeSet(msg, @"content", text);
    DAISparkSafeSet(msg, @"text", text);
    DAISparkSafeSet(msg, @"aweType", @(700));
    DAISparkSafeSet(msg, @"messageType", @(7));
    if (targetUID.length > 0) {
        DAISparkSafeSet(msg, @"toUid", targetUID);
        DAISparkSafeSet(msg, @"toUserID", targetUID);
    }
    if (secUid.length > 0) {
        DAISparkSafeSet(msg, @"secToUid", secUid);
    }
    if (convID.length > 0) {
        DAISparkSafeSet(msg, @"conversationID", convID);
    }
    return msg;
}

static id DAISparkBuildTIMXSendModel(NSString *text, NSString *convID) {
    for (NSString *cn in @[@"TIMXOMessageNewProperty", @"TIMXSendMessageModel", @"TIMXMessageNewProperty", @"IESIMSendMessageInput"]) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        id prop = nil;
        @try { prop = [[cls alloc] init]; } @catch (NSException *e) { prop = nil; }
        if (!prop) continue;
        NSDictionary *dict = @{@"text": text ?: @"🔥", @"aweType": @(700)};
        DAISparkSafeSet(prop, @"content", dict);
        DAISparkSafeSet(prop, @"messageType", @(7));
        DAISparkSafeSet(prop, @"type", @(7));
        if (convID.length > 0) {
            DAISparkSafeSet(prop, @"belongingConversationIdentifier", convID);
            DAISparkSafeSet(prop, @"conversationID", convID);
        }
        return prop;
    }
    return nil;
}

static BOOL DAISparkTryInvokeTIMXConversationSend(id conv, NSString *text, NSString *convID, NSString **outMethodUsed) {
    if (!conv) return NO;
    id prop = DAISparkBuildTIMXSendModel(text, convID);
    if (prop) {
        // 1. -sendMessage:isSaveDB:error:
        SEL s1 = NSSelectorFromString(@"sendMessage:isSaveDB:error:");
        Method m1 = class_getInstanceMethod([conv class], s1);
        if (m1 && method_getNumberOfArguments(m1) == 5) {
            NSError *err = nil;
            @try {
                id res = ((id (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(conv, s1, prop, YES, &err);
                if (!err) {
                    if (outMethodUsed) *outMethodUsed = [NSString stringWithFormat:@"%@.sendMessage:isSaveDB:error:(%@)", NSStringFromClass([conv class]), res ?: @"ok"];
                    return YES;
                }
            } @catch (NSException *e) {}
        }
        // 2. -sendMessage:error:
        SEL s2 = NSSelectorFromString(@"sendMessage:error:");
        Method m2 = class_getInstanceMethod([conv class], s2);
        if (m2 && method_getNumberOfArguments(m2) == 4) {
            char arg3[16] = {0};
            method_getArgumentType(m2, 3, arg3, sizeof(arg3));
            if (arg3[0] == '^') {
                NSError *err = nil;
                @try {
                    id res = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(conv, s2, prop, &err);
                    if (!err) {
                        if (outMethodUsed) *outMethodUsed = [NSString stringWithFormat:@"%@.sendMessage:error:(%@)", NSStringFromClass([conv class]), res ?: @"ok"];
                        return YES;
                    }
                } @catch (NSException *e) {}
            }
        }
    }
    // 3. -sendMessageWithContent:type:error:
    SEL s3 = NSSelectorFromString(@"sendMessageWithContent:type:error:");
    Method m3 = class_getInstanceMethod([conv class], s3);
    if (m3 && method_getNumberOfArguments(m3) == 5) {
        NSError *err = nil;
        @try {
            NSDictionary *dict = @{@"text": text ?: @"🔥", @"aweType": @(700)};
            id res = ((id (*)(id, SEL, id, NSInteger, NSError **))objc_msgSend)(conv, s3, dict, 7, &err);
            if (!err) {
                if (outMethodUsed) *outMethodUsed = [NSString stringWithFormat:@"%@.sendMessageWithContent:type:error:(%@)", NSStringFromClass([conv class]), res ?: @"ok"];
                return YES;
            }
        } @catch (NSException *e) {}
    }
    return NO;
}

static void DAISparkSendNativeIMMessage(DAISparkFriend *target, NSString *text, void (^completion)(BOOL ok, NSString *detail)) {
    DAISparkProbeIMClassesOnce();
    NSString *myUID = DAISparkCurrentMyUID();
    if (myUID.length == 0 || target.uid.length == 0) {
        if (completion) completion(NO, @"未获取到登录账号或好友 UID");
        return;
    }
    NSString *convID = DAISparkConversationID(myUID, target.uid);
    NSString *msgText = text.length > 0 ? text : @"🔥";

    // Strategy 1: Native TIMXOConversation / IESIMConversation direct send (works directly on Douyin TIMX SDK!)
    id conv = DAISparkObtainNativeConversation(convID, target.uid, target.secUid);
    NSString *usedMethod = nil;
    if (conv && DAISparkTryInvokeTIMXConversationSend(conv, msgText, convID, &usedMethod)) {
        DAISparkRecordTrace([NSString stringWithFormat:@"✅ %@ -> %@", target.nickname, usedMethod]);
        if (completion) completion(YES, usedMethod);
        return;
    }

    // Strategy 2: AWEIM / IESIM Message Sender singletons with AWEIMTextMessage
    id aweMsg = DAISparkBuildAWEIMTextMessage(msgText, target.uid, target.secUid, convID);
    NSArray<NSString *> *senderClasses = @[
        @"AWEIMMessageSender",
        @"AWEIMSendMessageManager",
        @"IESIMSendMessageService",
        @"IESIMSendMessageManager",
        @"IESIMMessageSender",
        @"AWEIMMessageService",
        @"AWEIMShareImpl"
    ];
    for (NSString *cn in senderClasses) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        id sender = DAISparkResolveSingleton(cls);
        if (!sender) continue;

        if (aweMsg) {
            // 2a. -sendMessage:toConversationID:
            for (NSString *sn in @[@"sendMessage:toConversationID:", @"sendMessage:conversationID:"]) {
                SEL s = NSSelectorFromString(sn);
                Method m = class_getInstanceMethod([sender class], s);
                if (m && method_getNumberOfArguments(m) == 4) {
                    @try {
                        ((void (*)(id, SEL, id, id))objc_msgSend)(sender, s, aweMsg, convID);
                        NSString *desc = [NSString stringWithFormat:@"%@.%@", cn, sn];
                        DAISparkRecordTrace([NSString stringWithFormat:@"✅ %@ -> %@", target.nickname, desc]);
                        if (completion) completion(YES, desc);
                        return;
                    } @catch (NSException *e) {}
                }
            }
            // 2b. -sendMessage:toConversation:
            if (conv) {
                for (NSString *sn in @[@"sendMessage:toConversation:", @"sendMessage:inConversation:"]) {
                    SEL s = NSSelectorFromString(sn);
                    Method m = class_getInstanceMethod([sender class], s);
                    if (m && method_getNumberOfArguments(m) == 4) {
                        @try {
                            ((void (*)(id, SEL, id, id))objc_msgSend)(sender, s, aweMsg, conv);
                            NSString *desc = [NSString stringWithFormat:@"%@.%@", cn, sn];
                            DAISparkRecordTrace([NSString stringWithFormat:@"✅ %@ -> %@", target.nickname, desc]);
                            if (completion) completion(YES, desc);
                            return;
                        } @catch (NSException *e) {}
                    }
                }
            }
            // 2c. -sendMessage: (when conversationID / toUid already stamped on AWEIMTextMessage)
            SEL sOnly = NSSelectorFromString(@"sendMessage:");
            Method mOnly = class_getInstanceMethod([sender class], sOnly);
            if (mOnly && method_getNumberOfArguments(mOnly) == 3) {
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(sender, sOnly, aweMsg);
                    NSString *desc = [NSString stringWithFormat:@"%@.sendMessage:", cn];
                    DAISparkRecordTrace([NSString stringWithFormat:@"✅ %@ -> %@", target.nickname, desc]);
                    if (completion) completion(YES, desc);
                    return;
                } @catch (NSException *e) {}
            }
        }

        // 2d. Direct text send selectors
        for (NSString *sn in @[@"sendText:toUserID:completion:", @"sendTextMessage:toUserID:completion:", @"sendText:toConversationID:completion:"]) {
            SEL s = NSSelectorFromString(sn);
            Method m = class_getInstanceMethod([sender class], s);
            if (m && method_getNumberOfArguments(m) == 5) {
                NSString *dest = [sn containsString:@"Conversation"] ? convID : target.uid;
                @try {
                    void (^cb)(id) = ^(id r) {};
                    ((void (*)(id, SEL, id, id, id))objc_msgSend)(sender, s, msgText, dest, cb);
                    NSString *desc = [NSString stringWithFormat:@"%@.%@", cn, sn];
                    DAISparkRecordTrace([NSString stringWithFormat:@"✅ %@ -> %@", target.nickname, desc]);
                    if (completion) completion(YES, desc);
                    return;
                } @catch (NSException *e) {}
            }
        }
    }

    // Strategy 3: Async create conversation via TIMXOConversationManager then send
    for (NSString *mgrName in @[@"TIMXOConversationManager", @"IESIMConversationDataManager"]) {
        id mgr = DAISparkResolveSingleton(NSClassFromString(mgrName));
        if (!mgr) continue;
        SEL createSel = NSSelectorFromString(@"createConversationWithOtherParticipants:type:inInbox:completion:");
        Method mC = class_getInstanceMethod([mgr class], createSel);
        if (mC && method_getNumberOfArguments(mC) == 6) {
            @try {
                void (^cb)(id, NSError *) = ^(id createdConv, NSError *err) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSString *mUsed = nil;
                        if (createdConv && DAISparkTryInvokeTIMXConversationSend(createdConv, msgText, convID, &mUsed)) {
                            DAISparkRecordTrace([NSString stringWithFormat:@"✅ %@ -> create+%@", target.nickname, mUsed]);
                            if (completion) completion(YES, mUsed);
                        } else {
                            NSString *reason = [NSString stringWithFormat:@"创建会话后发送未命中(conv=%@, err=%@)",
                                                createdConv ? NSStringFromClass([createdConv class]) : @"nil",
                                                err.localizedDescription ?: @"无"];
                            DAISparkRecordTrace([NSString stringWithFormat:@"❌ %@ -> %@", target.nickname, reason]);
                            if (completion) completion(NO, reason);
                        }
                    });
                };
                ((void (*)(id, SEL, id, NSInteger, NSInteger, id))objc_msgSend)(mgr, createSel, @[target.uid], 1, 0, cb);
                return;
            } @catch (NSException *e) {}
        }
    }

    NSString *failMsg = [NSString stringWithFormat:@"未匹配到 40.6.0 IM 发送通道 (conv=%@, aweMsg=%@)，请复制自检日志反馈",
                         conv ? NSStringFromClass([conv class]) : @"nil",
                         aweMsg ? @"YES" : @"NO"];
    DAISparkRecordTrace([NSString stringWithFormat:@"❌ %@ -> %@", target.nickname, failMsg]);
    if (completion) completion(NO, failMsg);
}

#pragma mark - Batch Runner (Auto Check + Sequential Sending + Non-Overlapping Toasts)

static void DAISparkSendBatchSequentially(NSArray<DAISparkFriend *> *targets, NSUInteger idx, BOOL isTestMode, NSString *myUID, NSInteger totalSelectedCount, NSInteger sentCountSoFar) {
    if (idx >= targets.count) {
        gSparkBatchRunning = NO;
        DAIConfig *cfg = [DAIConfig shared];
        if (!isTestMode && cfg.autoSparkShowAllDoneToast && sentCountSoFar > 0) {
            DAISparkEnqueueToast([NSString stringWithFormat:@"✅ 今日火花已全部发送完毕（共 %ld 位）", (long)totalSelectedCount],
                                 [DAITheme emeraldAccent], 2.2);
        } else if (isTestMode) {
            DAISparkEnqueueToast([NSString stringWithFormat:@"🔥 测试发送结束：成功 %ld / %lu 位", (long)sentCountSoFar, (unsigned long)targets.count],
                                 sentCountSoFar > 0 ? [DAITheme emeraldAccent] : [DAITheme coralDanger], 2.2);
        }
        return;
    }

    DAISparkFriend *f = targets[idx];
    NSString *msgText = [DAIConfig shared].autoSparkMessageText;
    DAISparkSendNativeIMMessage(f, msgText, ^(BOOL ok, NSString *detail) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger nextSent = sentCountSoFar;
            if (ok) {
                nextSent++;
                if (!isTestMode) {
                    DAISparkMarkTargetSentToday(myUID, f.uid);
                }
                if (isTestMode || [DAIConfig shared].autoSparkShowToast) {
                    NSString *prefix = isTestMode ? @"🔥 测试发送成功" : @"🔥 续火花成功";
                    DAISparkEnqueueToast([NSString stringWithFormat:@"%@ → %@", prefix, f.nickname],
                                         [DAITheme emeraldAccent], 1.85);
                }
            } else {
                if (isTestMode || [DAIConfig shared].autoSparkShowToast) {
                    DAISparkEnqueueToast([NSString stringWithFormat:@"⚠️ 向「%@」发送失败（点自检查看）", f.nickname],
                                         [DAITheme coralDanger], 2.0);
                }
            }
            // Safe 1.2 ~ 1.8s interval between friends
            double delay = isTestMode ? 1.15 : (1.35 + ((double)arc4random_uniform(50) / 100.0));
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                DAISparkSendBatchSequentially(targets, idx + 1, isTestMode, myUID, totalSelectedCount, nextSent);
            });
        });
    });
}

#pragma mark - Mutual Friends Scanner & Picker VC (含底部「测试发送」按钮!)

@interface DAIAutoSparkTargetsVC : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *selectedCountLabel;
@property (nonatomic, strong) UIButton *testSendButton;
@property (nonatomic, strong) NSMutableArray<DAISparkFriend *> *friends;
@property (nonatomic, strong) NSMutableSet<NSString *> *seenUIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedUIDs;
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *avatarCache;
@property (nonatomic, strong, nullable) id followingManager;
@property (nonatomic, assign) BOOL isScanning;
@property (nonatomic, assign) BOOL cancelRequested;
@property (nonatomic, assign) NSInteger scannedFollowingTotal;
@end

@implementation DAIAutoSparkTargetsVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"发送对象 · 互关好友";
    [DAITheme applyAmberStyleToViewController:self];
    self.friends = [NSMutableArray array];
    self.seenUIDs = [NSMutableSet set];
    self.selectedUIDs = [NSMutableSet set];
    self.avatarCache = [[NSCache alloc] init];
    self.avatarCache.countLimit = 200;

    // Seed previously selected friends so selections are never lost
    NSString *myUID = DAISparkCurrentMyUID();
    NSArray<DAISparkFriend *> *saved = DAISparkLoadTargetsForUID(myUID);
    for (DAISparkFriend *f in saved) {
        [self.selectedUIDs addObject:f.uid];
        [self.seenUIDs addObject:f.uid];
        [self.friends addObject:f];
    }

    UIBarButtonItem *rescanBtn = [[UIBarButtonItem alloc] initWithTitle:@"扫描互关" style:UIBarButtonItemStylePlain target:self action:@selector(startScanMutualFriends)];
    UIBarButtonItem *toggleAllBtn = [[UIBarButtonItem alloc] initWithTitle:@"全选" style:UIBarButtonItemStylePlain target:self action:@selector(toggleSelectAll)];
    self.navigationItem.rightBarButtonItems = @[rescanBtn, toggleAllBtn];

    [self buildUI];
    [self refreshBottomBar];
    // Auto-start scanning mutual friends immediately on open!
    [self startScanMutualFriends];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.cancelRequested = YES;
    [self persistSelection];
}

- (void)buildUI {
    UIView *headerBar = [[UIView alloc] init];
    headerBar.translatesAutoresizingMaskIntoConstraints = NO;
    headerBar.backgroundColor = [DAITheme cardBg];
    [self.view addSubview:headerBar];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [DAITheme amberLightText];
    self.statusLabel.numberOfLines = 2;
    self.statusLabel.text = @"正在准备扫描当前账号的互关好友…";
    [headerBar addSubview:self.statusLabel];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [DAITheme applyAmberStyleToTableView:self.tableView];
    [self.view addSubview:self.tableView];

    // Bottom fixed bar with prominent "🔥 测试发送" button
    UIView *bottomBar = [[UIView alloc] init];
    bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    bottomBar.backgroundColor = [DAITheme cardBg];
    bottomBar.layer.borderWidth = 0.6;
    bottomBar.layer.borderColor = [DAITheme cardBorder].CGColor;
    [self.view addSubview:bottomBar];

    self.selectedCountLabel = [[UILabel alloc] init];
    self.selectedCountLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.selectedCountLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.selectedCountLabel.textColor = [DAITheme primaryText];
    [bottomBar addSubview:self.selectedCountLabel];

    self.testSendButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.testSendButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.testSendButton.backgroundColor = [DAITheme amberAccent];
    [self.testSendButton setTitle:@"🔥 测试发送" forState:UIControlStateNormal];
    [self.testSendButton setTitleColor:[UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0] forState:UIControlStateNormal];
    self.testSendButton.titleLabel.font = [UIFont boldSystemFontOfSize:14.5];
    self.testSendButton.layer.cornerRadius = 12.0;
    [self.testSendButton addTarget:self action:@selector(testSendTapped) forControlEvents:UIControlEventTouchUpInside];
    [bottomBar addSubview:self.testSendButton];

    [NSLayoutConstraint activateConstraints:@[
        [headerBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [headerBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [headerBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [self.statusLabel.topAnchor constraintEqualToAnchor:headerBar.topAnchor constant:10],
        [self.statusLabel.bottomAnchor constraintEqualToAnchor:headerBar.bottomAnchor constant:-10],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:headerBar.leadingAnchor constant:16],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:headerBar.trailingAnchor constant:-16],

        [self.tableView.topAnchor constraintEqualToAnchor:headerBar.bottomAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:bottomBar.topAnchor],

        [bottomBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [bottomBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [bottomBar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [self.selectedCountLabel.leadingAnchor constraintEqualToAnchor:bottomBar.leadingAnchor constant:16],
        [self.selectedCountLabel.centerYAnchor constraintEqualToAnchor:self.testSendButton.centerYAnchor],
        [self.selectedCountLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.testSendButton.leadingAnchor constant:-12],

        [self.testSendButton.topAnchor constraintEqualToAnchor:bottomBar.topAnchor constant:12],
        [self.testSendButton.trailingAnchor constraintEqualToAnchor:bottomBar.trailingAnchor constant:-16],
        [self.testSendButton.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        [self.testSendButton.widthAnchor constraintEqualToConstant:136.0],
        [self.testSendButton.heightAnchor constraintEqualToConstant:42.0]
    ]];
}

- (void)persistSelection {
    NSString *myUID = DAISparkCurrentMyUID();
    NSMutableArray<DAISparkFriend *> *picked = [NSMutableArray array];
    for (DAISparkFriend *f in self.friends) {
        if (f.selected) [picked addObject:f];
    }
    DAISparkSaveTargetsForUID(myUID, picked);
}

- (void)refreshBottomBar {
    NSInteger cnt = 0;
    for (DAISparkFriend *f in self.friends) {
        if (f.selected) cnt++;
    }
    self.selectedCountLabel.text = [NSString stringWithFormat:@"已勾选 %ld / %lu 位互关", (long)cnt, (unsigned long)self.friends.count];
    self.testSendButton.alpha = (cnt > 0) ? 1.0 : 0.45;
    if (self.navigationItem.rightBarButtonItems.count >= 2) {
        UIBarButtonItem *toggleBtn = self.navigationItem.rightBarButtonItems[1];
        toggleBtn.title = (cnt > 0 && cnt == (NSInteger)self.friends.count) ? @"取消全选" : @"全选";
    }
}

- (void)toggleSelectAll {
    if (self.friends.count == 0) return;
    BOOL allOn = YES;
    for (DAISparkFriend *f in self.friends) {
        if (!f.selected) { allOn = NO; break; }
    }
    for (DAISparkFriend *f in self.friends) {
        f.selected = !allOn;
        if (f.selected) [self.selectedUIDs addObject:f.uid];
        else [self.selectedUIDs removeObject:f.uid];
    }
    [self persistSelection];
    [self refreshBottomBar];
    [self.tableView reloadData];
}

- (void)testSendTapped {
    [self persistSelection];
    NSMutableArray<DAISparkFriend *> *picked = [NSMutableArray array];
    for (DAISparkFriend *f in self.friends) {
        if (f.selected) [picked addObject:f];
    }
    if (picked.count == 0) {
        DAISparkEnqueueToast(@"请先勾选至少 1 位互关好友再测试发送", [DAITheme amberAccent], 1.8);
        return;
    }
    if (gSparkBatchRunning) {
        DAISparkEnqueueToast(@"正在发送中，请稍候…", [DAITheme amberAccent], 1.6);
        return;
    }
    NSString *msgText = [DAIConfig shared].autoSparkMessageText;
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"🔥 确认测试发送火花"
                                                                message:[NSString stringWithFormat:@"将立即向已勾选的 %lu 位互关好友各发送 1 条「%@」（测试发送不受今日次数和时段限制）。", (unsigned long)picked.count, msgText]
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [al addAction:[UIAlertAction actionWithTitle:@"立即测试发送" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        gSparkBatchRunning = YES;
        DAISparkEnqueueToast([NSString stringWithFormat:@"🔥 开始向 %lu 位好友测试发送「%@」…", (unsigned long)picked.count, msgText], [DAITheme amberAccent], 1.6);
        DAISparkSendBatchSequentially(picked, 0, YES, DAISparkCurrentMyUID(), picked.count, 0);
    }]];
    [self presentViewController:al animated:YES completion:nil];
}

#pragma mark - Mutual Friends Scanner (Douyin 40.6.0 AWEUserFollowingManager + AWENetworkService)

- (void)startScanMutualFriends {
    if (self.isScanning) return;
    NSString *myUID = DAISparkCurrentMyUID();
    NSString *mySecUID = DAISparkCurrentMySecUID();
    if (myUID.length == 0) {
        self.statusLabel.text = @"⚠️ 暂未获取到登录 ID，请先确认已登录抖音或切到「我」主页后重试";
        return;
    }
    self.isScanning = YES;
    self.cancelRequested = NO;
    self.scannedFollowingTotal = 0;
    self.statusLabel.text = [NSString stringWithFormat:@"正在扫描账号 %@ 的互关好友…", myUID];

    // Prefer native AWEUserFollowingManager first (verified in 40.6.0!)
    Class mgrCls = NSClassFromString(@"AWEUserFollowingManager");
    if (mgrCls) {
        SEL initSel = NSSelectorFromString(@"initWithUserID:");
        if ([mgrCls instancesRespondToSelector:initSel]) {
            @try {
                id mgr = ((id (*)(id, SEL, id))objc_msgSend)([mgrCls alloc], initSel, myUID);
                if (mgr && [mgr respondsToSelector:NSSelectorFromString(@"fetchUserFollowingWithCompletion:")]) {
                    self.followingManager = mgr;
                    [self fetchNextNativePage:1 myUID:myUID mySecUID:mySecUID];
                    return;
                }
            } @catch (NSException *e) {}
        }
    }
    [self fetchNetworkFollowingMaxTime:0 myUID:myUID mySecUID:mySecUID];
}

- (void)finishMutualScanWithNote:(NSString *)note {
    self.isScanning = NO;
    self.statusLabel.text = note;
    [self refreshBottomBar];
    [self.tableView reloadData];
}

- (BOOL)ingestPotentialMutualUserObj:(id)uObj {
    if (!uObj) return NO;
    NSString *uid = DAISparkStr(DAISparkKVC(uObj, @"userID"));
    if (uid.length == 0) return NO;
    self.scannedFollowingTotal++;
    NSInteger followStatus = [DAISparkKVC(uObj, @"followStatus") integerValue];
    NSInteger followerStatus = [DAISparkKVC(uObj, @"followerStatus") integerValue];
    if (followStatus != 2 && followerStatus != 1) return NO; // Strictly mutual friends only!

    if ([self.seenUIDs containsObject:uid]) return NO;
    [self.seenUIDs addObject:uid];

    DAISparkFriend *f = [[DAISparkFriend alloc] init];
    f.uid = uid;
    f.secUid = DAISparkStr(DAISparkKVC(uObj, @"secUserID"));
    NSString *nick = DAISparkStr(DAISparkKVC(uObj, @"nickname"));
    f.nickname = nick.length > 0 ? nick : uid;
    f.avatarURL = DAISparkExtractAvatarURL(DAISparkKVC(uObj, @"avatarThumb") ?: DAISparkKVC(uObj, @"avatarMedium"));
    f.selected = [self.selectedUIDs containsObject:uid];
    [self.friends addObject:f];
    return YES;
}

- (BOOL)ingestPotentialMutualUserDict:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return NO;
    NSString *uid = DAISparkStr(d[@"uid"]);
    if (uid.length == 0) return NO;
    self.scannedFollowingTotal++;
    NSInteger followStatus = [d[@"follow_status"] integerValue];
    NSInteger followerStatus = [d[@"follower_status"] integerValue];
    if (followStatus != 2 && followerStatus != 1) return NO;

    if ([self.seenUIDs containsObject:uid]) return NO;
    [self.seenUIDs addObject:uid];

    DAISparkFriend *f = [[DAISparkFriend alloc] init];
    f.uid = uid;
    f.secUid = DAISparkStr(d[@"sec_uid"]);
    NSString *nick = DAISparkStr(d[@"nickname"]);
    f.nickname = nick.length > 0 ? nick : uid;
    f.avatarURL = DAISparkExtractAvatarURL(d[@"avatar_thumb"] ?: d[@"avatar_medium"]);
    f.selected = [self.selectedUIDs containsObject:uid];
    [self.friends addObject:f];
    return YES;
}

- (void)fetchNextNativePage:(NSInteger)pageIdx myUID:(NSString *)myUID mySecUID:(NSString *)mySecUID {
    if (self.cancelRequested || !self.followingManager) {
        [self finishMutualScanWithNote:[NSString stringWithFormat:@"扫描完成：共发现 %lu 位互关好友", (unsigned long)self.friends.count]];
        return;
    }
    SEL fetchSel = NSSelectorFromString(@"fetchUserFollowingWithCompletion:");
    __weak typeof(self) weakSelf = self;
    __block BOOL handled = NO;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.cancelRequested || handled) return;
        handled = YES;
        if (pageIdx == 1 && s.scannedFollowingTotal == 0) {
            [s fetchNetworkFollowingMaxTime:0 myUID:myUID mySecUID:mySecUID];
        } else {
            [s finishMutualScanWithNote:[NSString stringWithFormat:@"✅ 扫描完成：共扫描 %ld 关注，找到 %lu 位互关好友", (long)s.scannedFollowingTotal, (unsigned long)s.friends.count]];
        }
    });

    @try {
        void (^cb)(id, id) = ^(id a1, id a2) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || s.cancelRequested || handled) return;
                handled = YES;

                id resp = nil;
                if ([a1 isKindOfClass:[NSArray class]] || DAISparkKVC(a1, @"userList") || DAISparkKVC(a1, @"followings")) resp = a1;
                else if ([a2 isKindOfClass:[NSArray class]] || DAISparkKVC(a2, @"userList") || DAISparkKVC(a2, @"followings")) resp = a2;

                NSArray *users = [resp isKindOfClass:[NSArray class]] ? (NSArray *)resp : (DAISparkKVC(resp, @"userList") ?: DAISparkKVC(resp, @"followings"));
                if (![users isKindOfClass:[NSArray class]] || users.count == 0) {
                    id mu = DAISparkKVC(s.followingManager, @"userList") ?: DAISparkKVC(s.followingManager, @"followingList");
                    if ([mu isKindOfClass:[NSArray class]]) users = mu;
                }
                if (![users isKindOfClass:[NSArray class]]) users = @[];

                if (pageIdx == 1 && users.count == 0) {
                    [s fetchNetworkFollowingMaxTime:0 myUID:myUID mySecUID:mySecUID];
                    return;
                }

                for (id item in users) {
                    if ([item isKindOfClass:[NSDictionary class]]) [s ingestPotentialMutualUserDict:(NSDictionary *)item];
                    else [s ingestPotentialMutualUserObj:item];
                }
                BOOL hasMore = [DAISparkKVC(resp, @"hasMore") boolValue] || [DAISparkKVC(s.followingManager, @"hasMore") boolValue];
                s.statusLabel.text = [NSString stringWithFormat:@"正在扫描第 %ld 页… 已扫描 %ld 人，找到 %lu 位互关好友", (long)pageIdx, (long)s.scannedFollowingTotal, (unsigned long)s.friends.count];
                [s refreshBottomBar];
                [s.tableView reloadData];

                if (hasMore && users.count > 0 && pageIdx < 100) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [s fetchNextNativePage:pageIdx + 1 myUID:myUID mySecUID:mySecUID];
                    });
                } else {
                    [s finishMutualScanWithNote:[NSString stringWithFormat:@"✅ 扫描完成：共扫描 %ld 关注，找到 %lu 位互关好友（勾选后自动保存）", (long)s.scannedFollowingTotal, (unsigned long)s.friends.count]];
                }
            });
        };
        ((void (*)(id, SEL, id))objc_msgSend)(self.followingManager, fetchSel, cb);
    } @catch (NSException *e) {
        handled = YES;
        [self fetchNetworkFollowingMaxTime:0 myUID:myUID mySecUID:mySecUID];
    }
}

- (void)fetchNetworkFollowingMaxTime:(long long)maxTime myUID:(NSString *)myUID mySecUID:(NSString *)mySecUID {
    if (self.cancelRequested) {
        [self finishMutualScanWithNote:[NSString stringWithFormat:@"已停止扫描（已找到 %lu 位互关好友）", (unsigned long)self.friends.count]];
        return;
    }
    NSMutableDictionary *params = [@{
        @"count": @"20",
        @"max_time": [NSString stringWithFormat:@"%lld", maxTime],
        @"offset": @"0",
        @"source_type": @"2"
    } mutableCopy];
    if (myUID.length > 0) params[@"user_id"] = myUID;
    if (mySecUID.length > 0) params[@"sec_user_id"] = mySecUID;

    Class netCls = NSClassFromString(@"AWENetworkService");
    SEL sel = NSSelectorFromString(@"getWithURLString:params:completion:");
    if (!netCls || ![netCls respondsToSelector:sel]) {
        [self finishMutualScanWithNote:[NSString stringWithFormat:@"扫描完成：找到 %lu 位互关好友", (unsigned long)self.friends.count]];
        return;
    }
    __weak typeof(self) weakSelf = self;
    @try {
        ((id (*)(id, SEL, NSString *, NSDictionary *, void (^)(id, NSError *)))objc_msgSend)(
            netCls, sel, @"https://aweme.snssdk.com/aweme/v1/user/following/list/", params, ^(id resp, NSError *err) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s || s.cancelRequested) return;
                    NSDictionary *json = [resp isKindOfClass:[NSDictionary class]] ? resp : nil;
                    NSArray *list = [json[@"followings"] isKindOfClass:[NSArray class]] ? json[@"followings"]
                        : ([json[@"user_list"] isKindOfClass:[NSArray class]] ? json[@"user_list"] : @[]);
                    for (NSDictionary *u in list) {
                        [s ingestPotentialMutualUserDict:u];
                    }
                    BOOL hasMore = [json[@"has_more"] boolValue];
                    long long nextMax = [json[@"min_time"] longLongValue];
                    s.statusLabel.text = [NSString stringWithFormat:@"正在扫描… 已扫 %ld 人，找到 %lu 位互关好友", (long)s.scannedFollowingTotal, (unsigned long)s.friends.count];
                    [s refreshBottomBar];
                    [s.tableView reloadData];
                    if (hasMore && nextMax > 0 && nextMax != maxTime && s.scannedFollowingTotal < 2000) {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            [s fetchNetworkFollowingMaxTime:nextMax myUID:myUID mySecUID:mySecUID];
                        });
                    } else {
                        [s finishMutualScanWithNote:[NSString stringWithFormat:@"✅ 扫描完成：共扫描 %ld 关注，找到 %lu 位互关好友", (long)s.scannedFollowingTotal, (unsigned long)s.friends.count]];
                    }
                });
            });
    } @catch (NSException *e) {
        [self finishMutualScanWithNote:[NSString stringWithFormat:@"扫描完成：找到 %lu 位互关好友", (unsigned long)self.friends.count]];
    }
}

#pragma mark - UITableViewDataSource / Delegate

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, self.friends.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [DAITheme cardBg];
    cell.tintColor = [DAITheme amberAccent];
    if (self.friends.count == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = self.isScanning ? @"正在扫描互关好友…" : @"暂未扫描到互关好友";
        cell.textLabel.textColor = [DAITheme secondaryText];
        cell.detailTextLabel.text = @"请确保已登录抖音并有互关好友，点右上角「扫描互关」重试";
        cell.detailTextLabel.textColor = [DAITheme secondaryText];
        cell.detailTextLabel.numberOfLines = 0;
        return cell;
    }

    DAISparkFriend *f = self.friends[indexPath.row];
    NSDictionary<NSString *, NSString *> *todayMap = DAISparkLoadTodaySentMap(DAISparkCurrentMyUID());
    NSString *sentTime = todayMap[f.uid];

    cell.textLabel.text = f.nickname;
    cell.textLabel.textColor = [DAITheme primaryText];
    cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    cell.detailTextLabel.text = sentTime.length > 0
        ? [NSString stringWithFormat:@"ID: %@ · 今日已发 (%@)", f.uid, sentTime]
        : [NSString stringWithFormat:@"ID: %@ · 今日未发送", f.uid];
    cell.detailTextLabel.textColor = sentTime.length > 0 ? [DAITheme emeraldAccent] : [DAITheme secondaryText];
    cell.accessoryType = f.selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;

    UIImage *cached = f.avatarURL.length > 0 ? [self.avatarCache objectForKey:f.avatarURL] : nil;
    if (cached) {
        cell.imageView.image = cached;
    } else {
        cell.imageView.image = [DAITheme amberSymbol:@"person.circle.fill" tint:[DAITheme amberAccent]];
        if (f.avatarURL.length > 0) {
            NSString *urlStr = f.avatarURL;
            __weak typeof(self) weakSelf = self;
            [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:urlStr] completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                if (data.length == 0) return;
                UIImage *img = [UIImage imageWithData:data];
                if (!img) return;
                UIGraphicsBeginImageContextWithOptions(CGSizeMake(34, 34), NO, 0);
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, 34, 34)] addClip];
                [img drawInRect:CGRectMake(0, 0, 34, 34)];
                UIImage *round = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                if (!round) return;
                [weakSelf.avatarCache setObject:round forKey:urlStr];
                dispatch_async(dispatch_get_main_queue(), ^{
                    UITableViewCell *vis = [weakSelf.tableView cellForRowAtIndexPath:indexPath];
                    if (vis) {
                        vis.imageView.image = round;
                        [vis setNeedsLayout];
                    }
                });
            }] resume];
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.friends.count == 0) return;
    DAISparkFriend *f = self.friends[indexPath.row];
    f.selected = !f.selected;
    if (f.selected) [self.selectedUIDs addObject:f.uid];
    else [self.selectedUIDs removeObject:f.uid];
    [self persistSelection];
    [self refreshBottomBar];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

@end

#pragma mark - Today Send Status Sub-Page (检测发送状态)

@interface DAIAutoSparkStatusVC : UITableViewController
@end

@implementation DAIAutoSparkStatusVC
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"今日发送状态";
    [DAITheme applyAmberStyleToViewController:self];
    [DAITheme applyAmberStyleToTableView:self.tableView];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"重置今日" style:UIBarButtonItemStylePlain target:self action:@selector(resetToday)];
}
- (void)resetToday {
    DAISparkResetTodaySentForUID(DAISparkCurrentMyUID());
    DAISparkEnqueueToast(@"已重置今日火花发送记录", [DAITheme amberAccent], 1.6);
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? [NSString stringWithFormat:@"今日勾选列表（%@）", DAISparkTodayDateKey()] : @"快捷操作";
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 1) return 1;
    NSArray *t = DAISparkLoadTargetsForUID(DAISparkCurrentMyUID());
    return MAX(1, t.count);
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    c.backgroundColor = [DAITheme cardBg];
    if (indexPath.section == 1) {
        c.textLabel.text = @"🔍 立即检测并自动补发今日未发好友";
        c.textLabel.textColor = [DAITheme amberAccent];
        c.textLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
        return c;
    }
    NSString *myUID = DAISparkCurrentMyUID();
    NSArray<DAISparkFriend *> *targets = DAISparkLoadTargetsForUID(myUID);
    if (targets.count == 0) {
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        c.textLabel.text = @"暂未勾选发送对象";
        c.textLabel.textColor = [DAITheme secondaryText];
        return c;
    }
    DAISparkFriend *f = targets[indexPath.row];
    NSDictionary *sentMap = DAISparkLoadTodaySentMap(myUID);
    NSString *tm = sentMap[f.uid];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.textLabel.text = f.nickname;
    c.textLabel.textColor = [DAITheme primaryText];
    c.detailTextLabel.text = tm.length > 0 ? [NSString stringWithFormat:@"✅ 已发 %@", tm] : @"⏳ 待发送";
    c.detailTextLabel.textColor = tm.length > 0 ? [DAITheme emeraldAccent] : [DAITheme amberLightText];
    return c;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        [DAIAutoSpark checkAndSendNowForce:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.tableView reloadData];
        });
    }
}
@end

#pragma mark - Main Auto Spark Settings VC (Warm Amber Charcoal · Matching User Layout)

@interface DAIAutoSparkSettingsVC : UITableViewController
@end

@implementation DAIAutoSparkSettingsVC

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"自动续火花";
    [DAITheme applyAmberStyleToViewController:self];
    [DAITheme applyAmberStyleToTableView:self.tableView];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    cell.backgroundColor = [DAITheme cardBg];
    cell.tintColor = [DAITheme amberAccent];
    if ([cell.accessoryView isKindOfClass:[UISwitch class]]) {
        ((UISwitch *)cell.accessoryView).onTintColor = [DAITheme amberAccent];
    }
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
    if (section == 0) return @"用户信息";
    if (section == 1) return @"自动续火花";
    return @"40.6.0 运行时自检";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"自动读取当前登录抖音账号 ID，勾选好友与每日续火花记录按账号独立保存。";
    if (section == 1) return @"每天最多向每位勾选的互关好友发送 1 次；仅在「允许发送时段」内自动发送，时段外绝不发送。上号检测与逐条发送提示采用防重叠队列陆续显示。";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return 7;
    return 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    DAIConfig *cfg = [DAIConfig shared];
    NSString *myUID = DAISparkCurrentMyUID();

    if (indexPath.section == 0) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        c.textLabel.text = @"我的 ID";
        c.textLabel.textColor = [DAITheme primaryText];
        c.detailTextLabel.text = myUID.length > 0 ? myUID : @"未检测到（点此刷新）";
        c.detailTextLabel.textColor = myUID.length > 0 ? [DAITheme amberLightText] : [DAITheme coralDanger];
        c.imageView.image = [DAITheme amberSymbol:@"person.crop.circle.fill" tint:[DAITheme amberAccent]];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return c;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            c.textLabel.text = @"启用自动续火花";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = @"每次上号自动检测今日是否已发送，一天仅发一次";
            c.detailTextLabel.textColor = [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"flame.fill" tint:[DAITheme coralDanger]];
            c.accessoryView = [DAITheme amberSwitchOn:cfg.autoSparkEnabled target:self action:@selector(toggleEnabled:)];
            return c;
        }
        if (indexPath.row == 1) {
            NSArray *targets = DAISparkLoadTargetsForUID(myUID);
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"发送对象（互关好友）";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = targets.count > 0 ? [NSString stringWithFormat:@"已选 %lu 位", (unsigned long)targets.count] : @"去扫描勾选";
            c.detailTextLabel.textColor = targets.count > 0 ? [DAITheme emeraldAccent] : [DAITheme amberLightText];
            c.imageView.image = [DAITheme amberSymbol:@"person.2.fill" tint:[DAITheme amberAccent]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        if (indexPath.row == 2) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"火花消息内容";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = cfg.autoSparkMessageText;
            c.detailTextLabel.textColor = [DAITheme amberLightText];
            c.imageView.image = [DAITheme amberSymbol:@"face.smiling.fill" tint:[DAITheme amberLightText]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        if (indexPath.row == 3) {
            NSArray *targets = DAISparkLoadTargetsForUID(myUID);
            NSDictionary *sent = DAISparkLoadTodaySentMap(myUID);
            NSInteger done = 0;
            for (DAISparkFriend *f in targets) if (sent[f.uid]) done++;
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"检测发送状态";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = targets.count > 0 ? [NSString stringWithFormat:@"今日 %ld/%lu", (long)done, (unsigned long)targets.count] : @"查看详情";
            c.detailTextLabel.textColor = (targets.count > 0 && done == (NSInteger)targets.count) ? [DAITheme emeraldAccent] : [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"eye.fill" tint:[DAITheme emeraldAccent]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        if (indexPath.row == 4) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            c.textLabel.text = @"允许自动发送时段";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = DAISparkWindowDisplayText();
            c.detailTextLabel.textColor = cfg.autoSparkTimeWindowEnabled ? [DAITheme amberLightText] : [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"clock.fill" tint:[DAITheme amberAccent]];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return c;
        }
        if (indexPath.row == 5) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            c.textLabel.text = @"显示检测与发送提示";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = @"上号检测及每成功发送 1 位时顶部陆续弹出提示";
            c.detailTextLabel.textColor = [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"bell.fill" tint:[DAITheme amberLightText]];
            c.accessoryView = [DAITheme amberSwitchOn:cfg.autoSparkShowToast target:self action:@selector(toggleShowToast:)];
            return c;
        }
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        c.textLabel.text = @"显示已全部发送提示";
        c.textLabel.textColor = [DAITheme primaryText];
        c.detailTextLabel.text = @"今日所有勾选好友均已发完时弹出完成提示";
        c.detailTextLabel.textColor = [DAITheme secondaryText];
        c.imageView.image = [DAITheme amberSymbol:@"checkmark.circle.fill" tint:[DAITheme emeraldAccent]];
        c.accessoryView = [DAITheme amberSwitchOn:cfg.autoSparkShowAllDoneToast target:self action:@selector(toggleShowAllDone:)];
        return c;
    }

    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = @"🔍 查看 40.6.0 自动续火花与 IM 发送自检";
    c.textLabel.textColor = [DAITheme emeraldAccent];
    c.imageView.image = [DAITheme amberSymbol:@"checkmark.seal.fill" tint:[DAITheme emeraldAccent]];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)toggleEnabled:(UISwitch *)sw {
    [DAIConfig shared].autoSparkEnabled = sw.on;
    if (sw.on) {
        [DAIAutoSpark checkAndSendNowForce:YES];
    }
}
- (void)toggleShowToast:(UISwitch *)sw { [DAIConfig shared].autoSparkShowToast = sw.on; }
- (void)toggleShowAllDone:(UISwitch *)sw { [DAIConfig shared].autoSparkShowAllDoneToast = sw.on; }

- (NSInteger)parseHHMM:(NSString *)raw fallback:(NSInteger)fb {
    NSString *s = [[raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] stringByReplacingOccurrencesOfString:@"：" withString:@":"];
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@":"];
    if (parts.count == 2) {
        NSInteger h = [parts[0] integerValue];
        NSInteger m = [parts[1] integerValue];
        if (h >= 0 && h <= 23 && m >= 0 && m <= 59) return h * 60 + m;
    }
    return fb;
}

- (void)presentTimeWindowPicker {
    DAIConfig *cfg = [DAIConfig shared];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择允许自动发送的时间段"
                                                                   message:@"仅在所选时间段内自动续火花，时间段外绝不自动发送消息"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"全天允许（不限时段）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        cfg.autoSparkTimeWindowEnabled = NO;
        [self.tableView reloadData];
    }]];
    NSArray<NSDictionary *> *presets = @[
        @{@"t": @"08:00 - 23:00（白天至晚间）", @"s": @(8 * 60),  @"e": @(23 * 60)},
        @{@"t": @"09:00 - 21:00（常规日间）",   @"s": @(9 * 60),  @"e": @(21 * 60)},
        @{@"t": @"07:00 - 12:00（上午时段）",   @"s": @(7 * 60),  @"e": @(12 * 60)},
        @{@"t": @"18:00 - 23:59（晚间时段）",   @"s": @(18 * 60), @"e": @(23 * 60 + 59)},
        @{@"t": @"22:00 - 02:00（跨午夜时段）", @"s": @(22 * 60), @"e": @(2 * 60)}
    ];
    for (NSDictionary *p in presets) {
        [sheet addAction:[UIAlertAction actionWithTitle:p[@"t"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            cfg.autoSparkTimeWindowEnabled = YES;
            cfg.autoSparkStartMinute = [p[@"s"] integerValue];
            cfg.autoSparkEndMinute = [p[@"e"] integerValue];
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"自定义起止时间 (HH:MM)…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"自定义允许发送时段"
                                                                    message:@"请输入 24 小时制起止时间（支持跨午夜，例如 22:00 到 02:00）"
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"开始时间，如 08:00";
            tf.text = DAISparkFormatMinute(cfg.autoSparkStartMinute);
        }];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"结束时间，如 23:00";
            tf.text = DAISparkFormatMinute(cfg.autoSparkEndMinute);
        }];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [al addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *b) {
            NSInteger sMin = [self parseHHMM:al.textFields[0].text fallback:cfg.autoSparkStartMinute];
            NSInteger eMin = [self parseHHMM:al.textFields[1].text fallback:cfg.autoSparkEndMinute];
            cfg.autoSparkTimeWindowEnabled = YES;
            cfg.autoSparkStartMinute = sMin;
            cfg.autoSparkEndMinute = eMin;
            [self.tableView reloadData];
        }]];
        [self presentViewController:al animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentMessagePicker {
    DAIConfig *cfg = [DAIConfig shared];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择火花消息内容"
                                                                   message:@"默认发送 🔥 火花表情，也可选择抖音表情文案或自定义"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *preset in @[@"🔥", @"[火花]", @"🔥 续火花打卡~", @"[爱心]", @"[玫瑰]"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:preset style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            cfg.autoSparkMessageText = preset;
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"自定义文字 / 表情…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"自定义火花消息" message:nil preferredStyle:UIAlertControllerStyleAlert];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.text = cfg.autoSparkMessageText;
            tf.placeholder = @"例如 🔥 或 [火花]";
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [al addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *b) {
            cfg.autoSparkMessageText = al.textFields.firstObject.text ?: @"🔥";
            [self.tableView reloadData];
        }]];
        [self presentViewController:al animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        NSString *uid = DAISparkCurrentMyUID();
        if (uid.length > 0) {
            [UIPasteboard generalPasteboard].string = uid;
            DAISparkEnqueueToast([NSString stringWithFormat:@"已复制当前登录 ID：%@", uid], [DAITheme amberAccent], 1.7);
        } else {
            DAISparkEnqueueToast(@"未检测到登录态，请先切到「我」主页再返回刷新", [DAITheme coralDanger], 1.9);
        }
        [self.tableView reloadData];
        return;
    }
    if (indexPath.section == 1) {
        if (indexPath.row == 1) {
            [self.navigationController pushViewController:[[DAIAutoSparkTargetsVC alloc] init] animated:YES];
        } else if (indexPath.row == 2) {
            [self presentMessagePicker];
        } else if (indexPath.row == 3) {
            [self.navigationController pushViewController:[[DAIAutoSparkStatusVC alloc] init] animated:YES];
        } else if (indexPath.row == 4) {
            [self presentTimeWindowPicker];
        }
        return;
    }
    if (indexPath.section == 2) {
        NSString *rep = [DAIAutoSpark diagnosticReport];
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"自动续火花 40.6.0 自检" message:rep preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:@"复制日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = rep;
        }]];
        [al addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:al animated:YES completion:nil];
    }
}

@end

#pragma mark - Public API

@implementation DAIAutoSpark

+ (void)checkOnAppActive {
    if (![DAIConfig shared].autoSparkEnabled) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if ((now - gLastAutoCheckTime) < 40.0) return;
    gLastAutoCheckTime = now;

    // Wait briefly for Douyin login state & IM SDK initialization after launch/resume
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self checkAndSendNowForce:NO];
    });
}

+ (void)checkAndSendNowForce:(BOOL)forceCheck {
    DAIConfig *cfg = [DAIConfig shared];
    if (!forceCheck && !cfg.autoSparkEnabled) return;
    if (gSparkBatchRunning) return;

    NSString *myUID = DAISparkCurrentMyUID();
    if (myUID.length == 0) {
        if (forceCheck) DAISparkEnqueueToast(@"未检测到登录账号 ID，无法检测火花状态", [DAITheme coralDanger], 1.8);
        return;
    }
    NSArray<DAISparkFriend *> *targets = DAISparkLoadTargetsForUID(myUID);
    if (targets.count == 0) {
        if (forceCheck) DAISparkEnqueueToast(@"尚未勾选互关好友，请先进入「发送对象」勾选", [DAITheme amberAccent], 1.9);
        return;
    }

    if (cfg.autoSparkShowToast || forceCheck) {
        DAISparkEnqueueToast(@"🔍 正在检测今日火花发送状态…", [DAITheme amberAccent], 1.45);
    }

    NSDictionary<NSString *, NSString *> *todaySent = DAISparkLoadTodaySentMap(myUID);
    NSMutableArray<DAISparkFriend *> *unsent = [NSMutableArray array];
    for (DAISparkFriend *f in targets) {
        if (!todaySent[f.uid]) [unsent addObject:f];
    }

    if (unsent.count == 0) {
        if (cfg.autoSparkShowAllDoneToast || forceCheck) {
            DAISparkEnqueueToast([NSString stringWithFormat:@"✅ 今日全部 %lu 位好友火花已发送完毕", (unsigned long)targets.count],
                                 [DAITheme emeraldAccent], 2.0);
        }
        return;
    }

    // Enforce user's allowed sending time window strictly!
    if (!DAISparkIsNowInsideAllowedWindow()) {
        if (cfg.autoSparkShowToast || forceCheck) {
            DAISparkEnqueueToast([NSString stringWithFormat:@"⏰ 当前不在允许时段（%@），暂不自动发送", DAISparkWindowDisplayText()],
                                 [DAITheme amberLightText], 2.0);
        }
        return;
    }

    gSparkBatchRunning = YES;
    if (cfg.autoSparkShowToast || forceCheck) {
        DAISparkEnqueueToast([NSString stringWithFormat:@"🔥 检测到 %lu 位好友今日未发，开始自动续火花…", (unsigned long)unsent.count],
                             [DAITheme amberAccent], 1.6);
    }
    DAISparkSendBatchSequentially(unsent, 0, NO, myUID, targets.count, 0);
}

+ (NSString *)summaryTextForCurrentConfig {
    DAIConfig *cfg = [DAIConfig shared];
    NSString *myUID = DAISparkCurrentMyUID();
    NSArray *targets = DAISparkLoadTargetsForUID(myUID);
    if (!cfg.autoSparkEnabled) {
        return targets.count > 0
            ? [NSString stringWithFormat:@"已关闭 · 已选 %lu 位互关好友", (unsigned long)targets.count]
            : @"扫描互关好友 · 时段控制 · 每日自动发火花";
    }
    NSDictionary *sent = DAISparkLoadTodaySentMap(myUID);
    NSInteger done = 0;
    for (DAISparkFriend *f in targets) if (sent[f.uid]) done++;
    return [NSString stringWithFormat:@"已开启 · 今日 %ld/%lu · %@", (long)done, (unsigned long)targets.count, DAISparkWindowDisplayText()];
}

+ (NSString *)diagnosticReport {
    DAISparkInitOnce();
    DAISparkProbeIMClassesOnce();
    DAIConfig *cfg = [DAIConfig shared];
    NSString *myUID = DAISparkCurrentMyUID();
    NSArray *targets = DAISparkLoadTargetsForUID(myUID);
    NSDictionary *sent = DAISparkLoadTodaySentMap(myUID);

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"虎渐渐抖音助手 v%@ · 自动续火花 40.6.0 自检\n", [DAIConfig pluginVersion]];
    [out appendString:@"====================================\n"];
    [out appendFormat:@"登录 UID：%@ · 开关：%@\n", myUID.length > 0 ? myUID : @"未检测到", cfg.autoSparkEnabled ? @"开" : @"关"];
    [out appendFormat:@"消息内容：%@ · 允许时段：%@ (%@)\n",
     cfg.autoSparkMessageText, DAISparkWindowDisplayText(), DAISparkIsNowInsideAllowedWindow() ? @"当前在时段内" : @"当前在时段外"];
    [out appendFormat:@"已选互关：%lu 位 · 今日已发：%lu 位\n", (unsigned long)targets.count, (unsigned long)sent.count];
    os_unfair_lock_lock(&gSparkLock);
    if (gSparkSendTraces.count > 0) {
        [out appendFormat:@"最近发送记录：\n%@\n", [gSparkSendTraces componentsJoinedByString:@"\n"]];
    }
    os_unfair_lock_unlock(&gSparkLock);
    [out appendFormat:@"40.6.0 IM 发送类探测：\n%@\n", gSparkIMClassProbeSummary ?: @"无"];
    return out;
}

+ (UIViewController *)createSettingsViewController {
    return [[DAIAutoSparkSettingsVC alloc] init];
}

@end
