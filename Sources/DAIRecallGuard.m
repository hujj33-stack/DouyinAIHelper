#import "DAIRecallGuard.h"
#import "DAIConfig.h"
#import "DAITheme.h"
#import "DAISafeHook.h"
#import "DAIVideoExtractor.h"
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Storage Keys & Runtime Caches

static NSString * const kDAIRecallArchiveKey = @"dai_v45_recall_archive_list";
static NSString * const kDAIRecallContentCacheKey = @"dai_v45_recall_content_cache";
static const NSInteger kDAIRecallBadgeTag = 948791;
static const char kDAIAssocSavedContentKey = 0;
static const char kDAIAssocWasRecalledKey = 0;

static BOOL gDAIRecallInstalled = NO;
static NSMutableArray<NSString *> *gDAIRecallHookLogs = nil;
static dispatch_queue_t gDAIRecallStateQueue = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *gDAIMemoryContentMap = nil; // msgKey -> original content dict
static NSMutableSet<NSString *> *gDAIRecalledKeySet = nil;                           // msgKeys known recalled
static NSMutableSet<NSString *> *gDAIToastedKeySet = nil;                            // dedupe toast per msgKey

// Direct lock-free static IMPs captured BEFORE method_setImplementation (zero race, zero dict lookup on TIMX background threads!)
static IMP gOrig_TIMX_SetContent = NULL;
static IMP gOrig_TIMX_Content = NULL;
static IMP gOrig_TIMX_SetRecalled = NULL;
static IMP gOrig_TIMX_Recalled = NULL;
static IMP gOrig_TIMX_ApplyAttr1 = NULL;
static IMP gOrig_TIMX_ApplyAttr2 = NULL;
static IMP gOrig_IMVM_SetupMsg = NULL;
static IMP gOrig_IMList_WillDisp = NULL;

static void DAIRInitStateOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gDAIRecallStateQueue = dispatch_queue_create("com.hujianjian.recall.state", DISPATCH_QUEUE_SERIAL);
        gDAIMemoryContentMap = [NSMutableDictionary dictionary];
        gDAIRecalledKeySet = [NSMutableSet set];
        gDAIToastedKeySet = [NSMutableSet set];

        // Reload persisted recalled content snapshots (last 60) so re-entering chat after restart still shows original
        NSDictionary *savedMap = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kDAIRecallContentCacheKey];
        if ([savedMap isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in savedMap) {
                id v = savedMap[k];
                if ([v isKindOfClass:[NSDictionary class]]) {
                    gDAIMemoryContentMap[k] = v;
                    [gDAIRecalledKeySet addObject:k];
                }
            }
        }
        NSArray *arch = [[NSUserDefaults standardUserDefaults] arrayForKey:kDAIRecallArchiveKey];
        if ([arch isKindOfClass:[NSArray class]]) {
            for (id item in arch) {
                if ([item isKindOfClass:[NSDictionary class]]) {
                    NSString *mk = item[@"msgKey"];
                    if ([mk isKindOfClass:[NSString class]] && mk.length > 0) {
                        [gDAIRecalledKeySet addObject:mk];
                    }
                }
            }
        }
    });
}

static void DAIRLogHook(NSString *clsName, NSString *selName, BOOL ok, NSString *detail) {
    if (!gDAIRecallHookLogs) gDAIRecallHookLogs = [NSMutableArray array];
    NSString *line = [NSString stringWithFormat:@"%@ %@.%@ %@", ok ? @"✅" : @"⚪", clsName, selName, detail ?: @""];
    [gDAIRecallHookLogs addObject:line];
}

static NSString *DAIRMethodTypeDesc(Class cls, SEL sel) {
    if (!cls || !sel) return @"(类不存在)";
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return @"(方法不存在)";
    const char *enc = method_getTypeEncoding(m);
    return enc ? [NSString stringWithUTF8String:enc] : @"(未知签名)";
}

#pragma mark - Safe Property & Content Helpers

static id DAIRKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static NSString *DAIRStr(id v) {
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}

static BOOL DAIRContentIsExplicitRecallPlaceholder(id content) {
    if (!content) return NO;
    if ([content isKindOfClass:[NSString class]]) {
        return [(NSString *)content isEqualToString:@"Recall Content Hided"];
    }
    if ([content isKindOfClass:[NSDictionary class]]) {
        id textVal = ((NSDictionary *)content)[@"text"];
        if ([textVal isKindOfClass:[NSString class]]) {
            return [(NSString *)textVal isEqualToString:@"Recall Content Hided"];
        }
    }
    return NO;
}

static BOOL DAIRContentIsValidSnapshot(id content) {
    if (![content isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *d = (NSDictionary *)content;
    if (d.count == 0) return NO;
    return !DAIRContentIsExplicitRecallPlaceholder(d);
}

static Class DAIROwnerClassForSelector(Class startCls, SEL sel) {
    Class c = startCls;
    while (c) {
        NSString *name = NSStringFromClass(c);
        if (![name hasPrefix:@"TIMX"] && ![name hasPrefix:@"TIMO"] && ![name hasPrefix:@"AWEIM"] && ![name hasPrefix:@"IESIM"]) {
            break;
        }
        unsigned int count = 0;
        Method *list = class_copyMethodList(c, &count);
        BOOL found = NO;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(list[i]) == sel) { found = YES; break; }
        }
        if (list) free(list);
        if (found) return c;
        c = class_getSuperclass(c);
    }
    return startCls;
}

static NSString *DAIRMessageKeyForTIMX(id msg) {
    if (!msg) return @"";
    NSString *sid = DAIRStr(DAIRKVC(msg, @"serverMessageID"));
    if (sid.length > 0 && ![sid isEqualToString:@"0"]) return [NSString stringWithFormat:@"s:%@", sid];
    NSString *ident = DAIRStr(DAIRKVC(msg, @"identifier"));
    if (ident.length > 0) return [NSString stringWithFormat:@"i:%@", ident];
    NSString *mid = DAIRStr(DAIRKVC(msg, @"messageID"));
    if (mid.length > 0) return [NSString stringWithFormat:@"m:%@", mid];
    return @"";
}

static NSString *DAIRHumanSummaryFromContent(NSDictionary *content, id msg) {
    if ([content isKindOfClass:[NSDictionary class]]) {
        // 1. Plain text message
        NSString *text = DAIRStr(content[@"text"]);
        if (text.length > 0 && ![text isEqualToString:@"Recall Content Hided"]) {
            return text;
        }
        // 2. Shared video / card / title
        for (NSString *k in @[@"title", @"item_title", @"desc", @"content_title", @"aweType_desc", @"display_name", @"hint"]) {
            NSString *v = DAIRStr(content[k]);
            if (v.length > 0) {
                return [NSString stringWithFormat:@"[卡片/分享] %@", v];
            }
        }
        // 3. Emoji / Sticker / Image / Video / Audio detection
        if (content[@"display_name"] || content[@"animate_url"] || content[@"static_url"] || content[@"sticker_id"]) {
            return @"[表情包消息]";
        }
        if (content[@"resource_url"] || content[@"md5"] || content[@"origin_url"] || content[@"image_url"]) {
            return @"[图片 / 媒体消息]";
        }
        if (content[@"video_id"] || content[@"cover_url"] || content[@"aweme_id"] || content[@"itemId"]) {
            NSString *aid = DAIRStr(content[@"aweme_id"] ?: content[@"itemId"]);
            return aid.length > 0 ? [NSString stringWithFormat:@"[分享视频 #%@]", aid] : @"[视频消息]";
        }
        if (content[@"duration"] || content[@"skey"] || content[@"voice_url"]) {
            return @"[语音消息]";
        }
        // Fallback: compact JSON snippet
        @try {
            if ([NSJSONSerialization isValidJSONObject:content]) {
                NSData *jd = [NSJSONSerialization dataWithJSONObject:content options:0 error:nil];
                if (jd.length > 0) {
                    NSString *js = [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding];
                    if (js.length > 140) js = [[js substringToIndex:140] stringByAppendingString:@"…"];
                    return js ?: @"[富文本消息]";
                }
            }
        } @catch (NSException *e) {}
    }
    return @"[非文本消息 / 媒体消息]";
}

static id DAIRReadRawContentBypassingHook(id msg) {
    if (!msg) return nil;
    if (gOrig_TIMX_Content) {
        return ((id (*)(id, SEL))gOrig_TIMX_Content)(msg, NSSelectorFromString(@"content"));
    }
    return DAIRKVC(msg, @"content");
}

static BOOL DAIRReadRawRecalledBypassingHook(id msg) {
    if (!msg) return NO;
    if (gOrig_TIMX_Recalled) {
        return ((BOOL (*)(id, SEL))gOrig_TIMX_Recalled)(msg, NSSelectorFromString(@"recalled"));
    }
    id v = DAIRKVC(msg, @"recalled");
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
}

static BOOL DAIRIsMessageKeyRecalled(NSString *msgKey);

static BOOL DAIRMessageMarkedRecalledFast(id msg) {
    if (!msg) return NO;
    id assoc = objc_getAssociatedObject(msg, &kDAIAssocWasRecalledKey);
    if ([assoc boolValue]) return YES;
    NSString *mk = DAIRMessageKeyForTIMX(msg);
    return (mk.length > 0 && DAIRIsMessageKeyRecalled(mk));
}

#pragma mark - Caching & Persistent Amber Vault

static void DAIRCacheValidContent(id msg, NSDictionary *content) {
    if (!msg || !DAIRContentIsValidSnapshot(content)) return;
    DAIRInitStateOnce();

    // Shallow JSON-safe copy to avoid mutation by TIMX
    NSDictionary *copyDict = [content copy];
    objc_setAssociatedObject(msg, &kDAIAssocSavedContentKey, copyDict, OBJC_ASSOCIATION_COPY_NONATOMIC);

    NSString *msgKey = DAIRMessageKeyForTIMX(msg);
    if (msgKey.length == 0) return;

    dispatch_sync(gDAIRecallStateQueue, ^{
        gDAIMemoryContentMap[msgKey] = copyDict;
        // Keep in-memory dictionary bounded to 800 most recent messages (lightweight!)
        if (gDAIMemoryContentMap.count > 850) {
            NSArray *allKeys = gDAIMemoryContentMap.allKeys;
            NSInteger toRemove = (NSInteger)allKeys.count - 600;
            for (NSInteger i = 0; i < toRemove; i++) {
                NSString *rk = allKeys[i];
                if (![gDAIRecalledKeySet containsObject:rk]) {
                    [gDAIMemoryContentMap removeObjectForKey:rk];
                }
            }
        }
    });
}

static NSDictionary *DAIRLookupCachedContent(id msg) {
    if (!msg) return nil;
    id assoc = objc_getAssociatedObject(msg, &kDAIAssocSavedContentKey);
    if (DAIRContentIsValidSnapshot(assoc)) return (NSDictionary *)assoc;

    NSString *msgKey = DAIRMessageKeyForTIMX(msg);
    if (msgKey.length == 0) return nil;
    DAIRInitStateOnce();
    __block NSDictionary *found = nil;
    dispatch_sync(gDAIRecallStateQueue, ^{
        found = gDAIMemoryContentMap[msgKey];
    });
    return DAIRContentIsValidSnapshot(found) ? found : nil;
}

static BOOL DAIRIsMessageKeyRecalled(NSString *msgKey) {
    if (msgKey.length == 0) return NO;
    DAIRInitStateOnce();
    __block BOOL yes = NO;
    dispatch_sync(gDAIRecallStateQueue, ^{
        yes = [gDAIRecalledKeySet containsObject:msgKey];
    });
    return yes;
}

static void DAIRShowRecallAmberToast(NSString *summaryText) {
    if (![DAIConfig shared].recallShowToast) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (!win) return;
        NSString *preview = summaryText ?: @"[消息]";
        if (preview.length > 36) preview = [[preview substringToIndex:36] stringByAppendingString:@"…"];

        UIView *banner = [[UIView alloc] init];
        banner.backgroundColor = [DAITheme cardBg];
        banner.layer.cornerRadius = 14.0;
        banner.layer.borderWidth = 1.0;
        banner.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.75].CGColor;
        banner.layer.shadowColor = [UIColor blackColor].CGColor;
        banner.layer.shadowOpacity = 0.4;
        banner.layer.shadowRadius = 10;
        banner.layer.shadowOffset = CGSizeMake(0, 4);

        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = [NSString stringWithFormat:@"🛡️ 已防撤回：%@", preview];
        lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        lbl.textColor = [DAITheme amberLightText];
        lbl.numberOfLines = 2;
        lbl.textAlignment = NSTextAlignmentCenter;

        CGFloat maxW = MIN(win.bounds.size.width - 40.0, 340.0);
        CGSize textSz = [lbl sizeThatFits:CGSizeMake(maxW - 28.0, 60.0)];
        CGFloat bw = MAX(180.0, textSz.width + 28.0);
        CGFloat bh = MAX(38.0, textSz.height + 16.0);
        CGFloat topY = win.safeAreaInsets.top + 10.0;
        banner.frame = CGRectMake((win.bounds.size.width - bw) * 0.5, topY - 20.0, bw, bh);
        lbl.frame = CGRectMake(14.0, 8.0, bw - 28.0, bh - 16.0);
        [banner addSubview:lbl];
        banner.alpha = 0.0;
        [win addSubview:banner];

        [UIView animateWithDuration:0.25 animations:^{
            banner.alpha = 1.0;
            banner.frame = CGRectMake((win.bounds.size.width - bw) * 0.5, topY, bw, bh);
        } completion:^(BOOL finished) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.25 animations:^{
                    banner.alpha = 0.0;
                } completion:^(BOOL f2) {
                    [banner removeFromSuperview];
                }];
            });
        }];
    });
}

static NSDictionary *DAIRSanitizeDictForPlist(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return @{};
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (id k in dict) {
        if (![k isKindOfClass:[NSString class]]) continue;
        id v = dict[k];
        if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]]) {
            out[k] = v;
        } else if ([v isKindOfClass:[NSDictionary class]]) {
            out[k] = DAIRSanitizeDictForPlist(v);
        }
    }
    return out;
}

static void DAIRArchiveRecalledMessage(id msg, NSDictionary * _Nullable originalContent) {
    if (!msg) return;
    DAIRInitStateOnce();

    objc_setAssociatedObject(msg, &kDAIAssocWasRecalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSString *msgKey = DAIRMessageKeyForTIMX(msg);
    if (msgKey.length == 0) {
        msgKey = [NSString stringWithFormat:@"ptr:%p", msg];
    }

    NSDictionary *snapshot = DAIRContentIsValidSnapshot(originalContent) ? originalContent : DAIRLookupCachedContent(msg);
    if (DAIRContentIsValidSnapshot(snapshot)) {
        objc_setAssociatedObject(msg, &kDAIAssocSavedContentKey, [snapshot copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
    }

    NSString *summary = DAIRHumanSummaryFromContent(snapshot, msg);
    NSString *sender = DAIRStr(DAIRKVC(msg, @"sender"));
    NSString *convId = DAIRStr(DAIRKVC(msg, @"belongingConversationIdentifier") ?: DAIRKVC(msg, @"conversationID"));

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm:ss";
    NSString *timeStr = [df stringFromDate:[NSDate date]];

    __block BOOL shouldToast = NO;
    dispatch_sync(gDAIRecallStateQueue, ^{
        [gDAIRecalledKeySet addObject:msgKey];
        if (DAIRContentIsValidSnapshot(snapshot)) {
            gDAIMemoryContentMap[msgKey] = snapshot;
        }
        if (![gDAIToastedKeySet containsObject:msgKey]) {
            [gDAIToastedKeySet addObject:msgKey];
            shouldToast = YES;
        }

        // Persist archive (up to 100 entries, deduped by msgKey)
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSMutableArray *list = [[ud arrayForKey:kDAIRecallArchiveKey] mutableCopy] ?: [NSMutableArray array];
        BOOL exists = NO;
        for (NSUInteger i = 0; i < list.count; i++) {
            NSDictionary *entry = list[i];
            if ([entry isKindOfClass:[NSDictionary class]] && [entry[@"msgKey"] isEqualToString:msgKey]) {
                // Upgrade entry if we now have better text than fallback
                if ([entry[@"summary"] hasPrefix:@"["] && ![summary hasPrefix:@"["]) {
                    NSMutableDictionary *mut = [entry mutableCopy];
                    mut[@"summary"] = summary;
                    list[i] = mut;
                }
                exists = YES;
                break;
            }
        }
        if (!exists) {
            NSDictionary *rec = @{
                @"msgKey": msgKey,
                @"time": timeStr ?: @"",
                @"sender": sender.length > 0 ? sender : @"对方",
                @"conversation": convId ?: @"",
                @"summary": summary ?: @"[已撤回消息]"
            };
            [list insertObject:rec atIndex:0];
            while (list.count > 100) [list removeLastObject];
        }
        [ud setObject:list forKey:kDAIRecallArchiveKey];

        // Persist recalled original content dictionary for post-restart retention (last 60)
        if (DAIRContentIsValidSnapshot(snapshot)) {
            NSMutableDictionary *persisted = [[ud dictionaryForKey:kDAIRecallContentCacheKey] mutableCopy] ?: [NSMutableDictionary dictionary];
            persisted[msgKey] = DAIRSanitizeDictForPlist(snapshot);
            while (persisted.count > 60) {
                NSString *firstK = persisted.allKeys.firstObject;
                if (firstK) [persisted removeObjectForKey:firstK]; else break;
            }
            [ud setObject:persisted forKey:kDAIRecallContentCacheKey];
        }
    });

    if (shouldToast) {
        DAIRShowRecallAmberToast(summary);
    }
}

#pragma mark - TIMXOMessage Hooks (Direct Lock-Free Static IMPs — ZERO Corruption!)

static void DAI_Hook_TIMX_SetContent(id self, SEL _cmd, id newContent) {
    IMP orig = gOrig_TIMX_SetContent;
    if (![DAIConfig shared].recallGuardEnabled) {
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, newContent);
        return;
    }

    if (DAIRContentIsValidSnapshot(newContent)) {
        DAIRCacheValidContent(self, (NSDictionary *)newContent);
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, newContent);
        return;
    }

    NSDictionary *saved = DAIRLookupCachedContent(self);
    if (DAIRContentIsValidSnapshot(saved) &&
        (DAIRContentIsExplicitRecallPlaceholder(newContent) || (!newContent && DAIRReadRawRecalledBypassingHook(self)))) {
        DAIRArchiveRecalledMessage(self, saved);
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, saved);
        return;
    }

    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, newContent);
}

static id DAI_Hook_TIMX_Content(id self, SEL _cmd) {
    IMP orig = gOrig_TIMX_Content;
    id raw = orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;

    if (![DAIConfig shared].recallGuardEnabled) {
        return raw;
    }

    if (DAIRContentIsValidSnapshot(raw)) {
        DAIRCacheValidContent(self, (NSDictionary *)raw);
        return raw;
    }

    // ONLY substitute saved content if this message was explicitly marked recalled or received "Recall Content Hided"!
    if (DAIRMessageMarkedRecalledFast(self) || DAIRContentIsExplicitRecallPlaceholder(raw)) {
        NSDictionary *saved = DAIRLookupCachedContent(self);
        if (DAIRContentIsValidSnapshot(saved)) {
            return saved;
        }
    }
    return raw;
}

static void DAI_Hook_TIMX_SetRecalled(id self, SEL _cmd, BOOL recalled) {
    IMP orig = gOrig_TIMX_SetRecalled;
    if (![DAIConfig shared].recallGuardEnabled || !recalled) {
        if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, recalled);
        return;
    }

    id rawContent = DAIRReadRawContentBypassingHook(self);
    NSDictionary *snapshot = DAIRContentIsValidSnapshot(rawContent) ? (NSDictionary *)rawContent : DAIRLookupCachedContent(self);
    DAIRArchiveRecalledMessage(self, snapshot);

    if (DAIRContentIsValidSnapshot(snapshot)) {
        if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, NO);
        return;
    }
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, recalled);
}

static BOOL DAI_Hook_TIMX_Recalled(id self, SEL _cmd) {
    IMP orig = gOrig_TIMX_Recalled;
    BOOL raw = orig ? ((BOOL (*)(id, SEL))orig)(self, _cmd) : NO;

    if (![DAIConfig shared].recallGuardEnabled || !raw) {
        return raw;
    }

    NSDictionary *saved = DAIRLookupCachedContent(self);
    if (DAIRContentIsValidSnapshot(saved)) {
        DAIRArchiveRecalledMessage(self, saved);
        return NO;
    }
    return raw;
}

static void DAI_Hook_TIMX_ApplyAttributesCommon(id self, SEL _cmd, id model, IMP orig) {
    if (![DAIConfig shared].recallGuardEnabled) {
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, model);
        return;
    }

    id beforeContent = DAIRReadRawContentBypassingHook(self);
    if (DAIRContentIsValidSnapshot(beforeContent)) {
        DAIRCacheValidContent(self, (NSDictionary *)beforeContent);
    }

    // ALWAYS call original hydration natively!
    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, model);

    id afterContent = DAIRReadRawContentBypassingHook(self);
    BOOL afterRecalled = DAIRReadRawRecalledBypassingHook(self);
    if (DAIRContentIsValidSnapshot(afterContent)) {
        DAIRCacheValidContent(self, (NSDictionary *)afterContent);
    }
    if (afterRecalled || DAIRContentIsExplicitRecallPlaceholder(afterContent)) {
        NSDictionary *saved = DAIRLookupCachedContent(self);
        if (DAIRContentIsValidSnapshot(saved)) {
            DAIRArchiveRecalledMessage(self, saved);
        }
    }
}

static void DAI_Hook_TIMX_ApplyAttr1(id self, SEL _cmd, id model) {
    DAI_Hook_TIMX_ApplyAttributesCommon(self, _cmd, model, gOrig_TIMX_ApplyAttr1);
}

static void DAI_Hook_TIMX_ApplyAttr2(id self, SEL _cmd, id model) {
    DAI_Hook_TIMX_ApplyAttributesCommon(self, _cmd, model, gOrig_TIMX_ApplyAttr2);
}

#pragma mark - AWEIMMessageViewModel & In-Chat Amber Badge

static void DAI_Hook_IMViewModel_SetupWithMessage(id self, SEL _cmd, id message) {
    if (gOrig_IMVM_SetupMsg) ((void (*)(id, SEL, id))gOrig_IMVM_SetupMsg)(self, _cmd, message);

    if (![DAIConfig shared].recallGuardEnabled || !message) return;
    id iesMsg = DAIRKVC(message, @"iesMessage") ?: message;
    id rawContent = DAIRReadRawContentBypassingHook(iesMsg);
    if (DAIRContentIsValidSnapshot(rawContent)) {
        DAIRCacheValidContent(iesMsg, (NSDictionary *)rawContent);
    }
}

static NSString *DAIRMessageKeyFromCell(id cell) {
    if (!cell) return @"";
    id vm = DAIRKVC(cell, @"viewModel") ?: DAIRKVC(cell, @"messageViewModel");
    id msg = DAIRKVC(cell, @"message") ?: DAIRKVC(vm, @"message");
    id ies = DAIRKVC(msg, @"iesMessage") ?: msg;
    if (ies) {
        id assoc = objc_getAssociatedObject(ies, &kDAIAssocWasRecalledKey);
        NSString *mk = DAIRMessageKeyForTIMX(ies);
        if (mk.length > 0) return mk;
        if ([assoc boolValue]) return [NSString stringWithFormat:@"ptr:%p", ies];
    }
    NSString *sid = DAIRStr(DAIRKVC(msg, @"serverMessageID") ?: DAIRKVC(vm, @"serverMessageID"));
    if (sid.length > 0 && ![sid isEqualToString:@"0"]) return [NSString stringWithFormat:@"s:%@", sid];
    return @"";
}

static void DAI_Hook_IMList_WillDisplayCell(id self, SEL _cmd, UITableView *tv, UITableViewCell *cell, NSIndexPath *ip) {
    if (gOrig_IMList_WillDisp) ((void (*)(id, SEL, id, id, id))gOrig_IMList_WillDisp)(self, _cmd, tv, cell, ip);

    if (![cell isKindOfClass:[UITableViewCell class]]) return;
    UIView *existing = [cell.contentView viewWithTag:kDAIRecallBadgeTag];

    if (![DAIConfig shared].recallGuardEnabled) {
        if (existing) existing.hidden = YES;
        return;
    }

    NSString *mk = DAIRMessageKeyFromCell(cell);
    BOOL recalled = (mk.length > 0 && DAIRIsMessageKeyRecalled(mk));
    if (!recalled) {
        if (existing) existing.hidden = YES;
        return;
    }

    UILabel *badge = [existing isKindOfClass:[UILabel class]] ? (UILabel *)existing : nil;
    if (!badge) {
        badge = [[UILabel alloc] init];
        badge.tag = kDAIRecallBadgeTag;
        badge.text = @"已防撤回";
        badge.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        badge.textColor = [DAITheme amberLightText];
        badge.backgroundColor = [DAITheme amberSoftBg];
        badge.textAlignment = NSTextAlignmentCenter;
        badge.layer.cornerRadius = 8.0;
        badge.layer.masksToBounds = YES;
        badge.layer.borderWidth = 0.7;
        badge.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.65].CGColor;
        [cell.contentView addSubview:badge];
    }
    badge.hidden = NO;
    CGFloat w = 52.0;
    CGFloat h = 16.0;
    CGFloat cw = cell.contentView.bounds.size.width;
    badge.frame = CGRectMake(MAX(12.0, cw - w - 12.0), 4.0, w, h);
    [cell.contentView bringSubviewToFront:badge];
}

#pragma mark - Amber Recall Archive ViewController

@interface DAIRecallArchiveViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *items;
@end

@implementation DAIRecallArchiveViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"私信撤回档案馆";
    [DAITheme applyAmberStyleToViewController:self];
    [DAITheme applyAmberStyleToTableView:self.tableView];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"清空" style:UIBarButtonItemStylePlain target:self action:@selector(clearAll)];
    [self reloadRecords];
}

- (void)reloadRecords {
    NSArray *arr = [[NSUserDefaults standardUserDefaults] arrayForKey:kDAIRecallArchiveKey];
    self.items = [arr isKindOfClass:[NSArray class]] ? [arr mutableCopy] : [NSMutableArray array];
    [self.tableView reloadData];
}

- (void)clearAll {
    if (self.items.count == 0) return;
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"清空撤回记录" message:@"确定清空所有已归档的被撤回私信记录？" preferredStyle:UIAlertControllerStyleAlert];
    [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [al addAction:[UIAlertAction actionWithTitle:@"确认清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        DAIRInitStateOnce();
        dispatch_sync(gDAIRecallStateQueue, ^{
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:kDAIRecallArchiveKey];
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:kDAIRecallContentCacheKey];
            [gDAIRecalledKeySet removeAllObjects];
            [gDAIToastedKeySet removeAllObjects];
        });
        [self reloadRecords];
    }]];
    [self presentViewController:al animated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.items.count > 0
        ? [NSString stringWithFormat:@"已拦截留存 %lu 条（点按复制原文，左滑可删除）", (unsigned long)self.items.count]
        : @"暂无拦截记录";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"仅记录开启防撤回后对方新撤回的私信（最多保留最近 100 条），纯本地存储，不上传任何数据。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, self.items.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [DAITheme cardBg];
    if (self.items.count == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"还没有拦截到对方撤回的私信";
        cell.textLabel.textColor = [DAITheme secondaryText];
        cell.detailTextLabel.text = @"开启私信防撤回后，对方撤回的新消息会自动保留在聊天框并同步归档到此";
        cell.detailTextLabel.textColor = [DAITheme secondaryText];
        cell.detailTextLabel.numberOfLines = 0;
        return cell;
    }

    NSDictionary *rec = self.items[indexPath.row];
    cell.textLabel.text = rec[@"summary"] ?: @"[已撤回消息]";
    cell.textLabel.textColor = [DAITheme primaryText];
    cell.textLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 发送者 %@", rec[@"time"] ?: @"", rec[@"sender"] ?: @"对方"];
    cell.detailTextLabel.textColor = [DAITheme amberLightText];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.items.count == 0) return;
    NSString *text = self.items[indexPath.row][@"summary"] ?: @"";
    [UIPasteboard generalPasteboard].string = text;
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"已复制原文" message:text preferredStyle:UIAlertControllerStyleAlert];
    [al addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:al animated:YES completion:nil];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return self.items.count > 0;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete && indexPath.row < self.items.count) {
        [self.items removeObjectAtIndex:indexPath.row];
        [[NSUserDefaults standardUserDefaults] setObject:self.items forKey:kDAIRecallArchiveKey];
        [self.tableView reloadData];
    }
}

@end

#pragma mark - Public API

/// Atomic pre-capture + ABI-verified swizzle: stores original IMP into *outOrig BEFORE publishing replacement!
static BOOL DAIRSwizzleDirect(Class startCls, SEL sel, char retCode, const char *argCodes, IMP repl, IMP *outOrig, Class *outOwner) {
    if (!startCls || !sel || !repl || !outOrig) return NO;
    Class owner = DAIROwnerClassForSelector(startCls, sel);
    if (outOwner) *outOwner = owner;
    Method m = class_getInstanceMethod(owner, sel);
    if (!m) return NO;
    // Capture current IMP into static slot FIRST before DAISafeSwizzle publishes replacement!
    IMP prev = method_getImplementation(m);
    if (!prev || prev == repl) return NO;
    *outOrig = prev;
    IMP actual = DAISafeSwizzle(owner, sel, NO, retCode, argCodes, repl);
    if (!actual) {
        *outOrig = NULL;
        return NO;
    }
    *outOrig = actual;
    return YES;
}

@implementation DAIRecallGuard

+ (void)installIfEnabled {
    if (![DAIConfig shared].recallGuardEnabled) return;
    if (gDAIRecallInstalled) return;
    gDAIRecallInstalled = YES;
    gDAIRecallHookLogs = [NSMutableArray array];
    DAIRInitStateOnce();

    // 1. TIMXOMessage exact verified hooks (40.6.0, lock-free direct static IMPs)
    Class timxCls = NSClassFromString(@"TIMXOMessage");
    if (timxCls) {
        Class o = nil;
        SEL sSetContent = NSSelectorFromString(@"setContent:");
        BOOL ok1 = DAIRSwizzleDirect(timxCls, sSetContent, 'v', "@", (IMP)DAI_Hook_TIMX_SetContent, &gOrig_TIMX_SetContent, &o);
        DAIRLogHook(NSStringFromClass(o ?: timxCls), @"setContent:", ok1, DAIRMethodTypeDesc(timxCls, sSetContent));

        SEL sContent = NSSelectorFromString(@"content");
        BOOL ok2 = DAIRSwizzleDirect(timxCls, sContent, '@', "", (IMP)DAI_Hook_TIMX_Content, &gOrig_TIMX_Content, &o);
        DAIRLogHook(NSStringFromClass(o ?: timxCls), @"content", ok2, DAIRMethodTypeDesc(timxCls, sContent));

        SEL sSetRecalled = NSSelectorFromString(@"setRecalled:");
        BOOL ok3 = DAIRSwizzleDirect(timxCls, sSetRecalled, 'v', "B", (IMP)DAI_Hook_TIMX_SetRecalled, &gOrig_TIMX_SetRecalled, &o);
        DAIRLogHook(NSStringFromClass(o ?: timxCls), @"setRecalled:", ok3, DAIRMethodTypeDesc(timxCls, sSetRecalled));

        SEL sRecalled = NSSelectorFromString(@"recalled");
        BOOL ok4 = DAIRSwizzleDirect(timxCls, sRecalled, 'B', "", (IMP)DAI_Hook_TIMX_Recalled, &gOrig_TIMX_Recalled, &o);
        DAIRLogHook(NSStringFromClass(o ?: timxCls), @"recalled", ok4, DAIRMethodTypeDesc(timxCls, sRecalled));

        SEL sApp1 = NSSelectorFromString(@"applyAttributesFromModel:");
        BOOL ok5 = DAIRSwizzleDirect(timxCls, sApp1, 'v', "@", (IMP)DAI_Hook_TIMX_ApplyAttr1, &gOrig_TIMX_ApplyAttr1, &o);
        DAIRLogHook(NSStringFromClass(o ?: timxCls), @"applyAttributesFromModel:", ok5, DAIRMethodTypeDesc(timxCls, sApp1));

        SEL sApp2 = NSSelectorFromString(@"applyAttributesFromModelV2:");
        BOOL ok6 = DAIRSwizzleDirect(timxCls, sApp2, 'v', "@", (IMP)DAI_Hook_TIMX_ApplyAttr2, &gOrig_TIMX_ApplyAttr2, &o);
        DAIRLogHook(NSStringFromClass(o ?: timxCls), @"applyAttributesFromModelV2:", ok6, DAIRMethodTypeDesc(timxCls, sApp2));
    } else {
        DAIRLogHook(@"TIMXOMessage", @"(class)", NO, @"未找到该类");
    }

    // 2. AWEIMMessageViewModel observation
    Class vmCls = NSClassFromString(@"AWEIMMessageViewModel");
    if (vmCls) {
        Class o = nil;
        SEL sSetup = NSSelectorFromString(@"setupWithMessage:");
        BOOL ok = DAIRSwizzleDirect(vmCls, sSetup, 'v', "@", (IMP)DAI_Hook_IMViewModel_SetupWithMessage, &gOrig_IMVM_SetupMsg, &o);
        DAIRLogHook(NSStringFromClass(o ?: vmCls), @"setupWithMessage:", ok, DAIRMethodTypeDesc(vmCls, sSetup));
    }

    // 3. AWEIMMessageListViewController in-chat Amber badge
    Class listCls = NSClassFromString(@"AWEIMMessageListViewController");
    if (listCls) {
        Class o = nil;
        SEL sDisp = @selector(tableView:willDisplayCell:forRowAtIndexPath:);
        BOOL ok = DAIRSwizzleDirect(listCls, sDisp, 'v', "@@@", (IMP)DAI_Hook_IMList_WillDisplayCell, &gOrig_IMList_WillDisp, &o);
        DAIRLogHook(NSStringFromClass(o ?: listCls), @"tableView:willDisplayCell:forRowAtIndexPath:", ok, DAIRMethodTypeDesc(listCls, sDisp));
    }
}

+ (NSUInteger)archivedRecallCount {
    NSArray *arr = [[NSUserDefaults standardUserDefaults] arrayForKey:kDAIRecallArchiveKey];
    return [arr isKindOfClass:[NSArray class]] ? arr.count : 0;
}

+ (void)presentRecallArchiveFromViewController:(UIViewController *)vc {
    if (!vc) return;
    DAIRecallArchiveViewController *archVC = [[DAIRecallArchiveViewController alloc] init];
    if (vc.navigationController) {
        [vc.navigationController pushViewController:archVC animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:archVC];
        [vc presentViewController:nav animated:YES completion:nil];
    }
}

+ (NSString *)summaryTextForCurrentConfig {
    DAIConfig *cfg = [DAIConfig shared];
    if (!cfg.recallGuardEnabled) return @"未开启";
    NSUInteger cnt = [self archivedRecallCount];
    return cnt > 0
        ? [NSString stringWithFormat:@"已开启 · 已归档 %lu 条撤回私信", (unsigned long)cnt]
        : @"已开启 · 实时守护私信防撤回";
}

+ (NSString *)hookDiagnosticReport {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"虎渐渐抖音助手 v%@ · 私信防撤回挂载自检\n", [DAIConfig pluginVersion]];
    [out appendString:@"====================================\n"];
    [out appendFormat:@"当前状态：%@\n", [self summaryTextForCurrentConfig]];
    [out appendFormat:@"已检测 Hook 节点：%lu 项\n\n", (unsigned long)gDAIRecallHookLogs.count];
    for (NSString *line in gDAIRecallHookLogs) {
        [out appendFormat:@"%@\n", line];
    }
    [out appendString:@"\n说明：✅ 表示 40.6.0 运行时签名完全匹配；本模块严格原样透传所有正常消息，绝不干扰私信收发。"];
    return out;
}

@end
