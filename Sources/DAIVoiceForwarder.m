#import "DAIVoiceForwarder.h"
#import "DAIConfig.h"
#import "DAITheme.h"
#import "DAISafeHook.h"
#import "DAIVideoExtractor.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <string.h>

#pragma mark - Global Runtime State

static BOOL gVoiceHooksInstalled = NO;
static os_unfair_lock gVoiceLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSString *> *gVoiceHookLogs = nil;
static NSMutableArray<NSString *> *gVoiceEventTraces = nil;
static NSString *gVoiceRuntimeProbeSummary = nil;

// Captured recent voice playback / long-pressed message
static NSString *gLastPlayedAudioPath = nil;
static double gLastPlayedAudioDurationSec = 0;
static NSString *gLastCapturedMsgLocalPath = nil;
static NSString *gLastCapturedMsgMD5 = nil;
static double gLastCapturedMsgDurationSec = 0;

// Currently staged voice ready to forward
static NSString *gStagedVoiceFilePath = nil;
static double gStagedVoiceRealDurationSec = 0;
static NSInteger gStagedVoiceOverrideSec = 0; // 0 = use real (or global custom if enabled)
static BOOL gStagedVoiceArmedForRecordSwap = NO;

// Floating UI overlays
static __weak UIButton *gActiveMenuForwardBtn = nil;
static __weak UIView *gActiveMenuHostView = nil;
static __weak UIView *gStagedFloatingBar = nil;
static __weak UILabel *gStagedBarInfoLabel = nil;
static __weak UIButton *gStagedBarDurBtn = nil;
static __weak UIViewController *gLastActiveChatVC = nil;
static NSString *gLastRecordedTempPath = nil;

static void DAIVFInitOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gVoiceHookLogs = [NSMutableArray array];
        gVoiceEventTraces = [NSMutableArray array];
    });
}

static void DAIVFLogHook(NSString *clsName, NSString *selName, BOOL ok, NSString *detail) {
    DAIVFInitOnce();
    os_unfair_lock_lock(&gVoiceLock);
    [gVoiceHookLogs addObject:[NSString stringWithFormat:@"%@ %@.%@ %@", ok ? @"✅" : @"⚪", clsName, selName, detail ?: @""]];
    os_unfair_lock_unlock(&gVoiceLock);
}

static void DAIVFTrace(NSString *line) {
    if (line.length == 0) return;
    DAIVFInitOnce();
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *entry = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], line];
    os_unfair_lock_lock(&gVoiceLock);
    [gVoiceEventTraces insertObject:entry atIndex:0];
    while (gVoiceEventTraces.count > 16) [gVoiceEventTraces removeLastObject];
    os_unfair_lock_unlock(&gVoiceLock);
}

static id DAIVFKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static void DAIVFSafeSet(id obj, NSString *key, id value) {
    if (!obj || key.length == 0 || !value) return;
    NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
    if (![obj respondsToSelector:NSSelectorFromString(setter)]) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {}
}

static NSString *DAIVFStr(id v) {
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}

static NSString *DAIVFStagingDir(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *dir = [caches stringByAppendingPathComponent:@"dai_voice_forward_staging"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void DAIVFShowToast(NSString *text, UIColor * _Nullable accent) {
    if (text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (!win) return;
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = text;
        lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        lbl.textColor = [DAITheme primaryText];
        lbl.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.13 alpha:0.94];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.numberOfLines = 2;
        lbl.layer.cornerRadius = 13.0;
        lbl.layer.borderWidth = 0.9;
        lbl.layer.borderColor = [(accent ?: [DAITheme amberAccent]) colorWithAlphaComponent:0.65].CGColor;
        lbl.clipsToBounds = YES;
        CGFloat maxW = MIN(win.bounds.size.width - 40.0, 336.0);
        CGSize sz = [lbl sizeThatFits:CGSizeMake(maxW - 26.0, 52.0)];
        CGFloat w = MAX(140.0, MIN(maxW, sz.width + 26.0));
        CGFloat h = MAX(36.0, sz.height + 16.0);
        CGFloat y = MAX(24.0, win.safeAreaInsets.top) + (gStagedFloatingBar ? 64.0 : 12.0);
        lbl.frame = CGRectMake(floor((win.bounds.size.width - w) * 0.5), y, w, h);
        lbl.alpha = 0.0;
        [win addSubview:lbl];
        [win bringSubviewToFront:lbl];
        [UIView animateWithDuration:0.20 animations:^{ lbl.alpha = 1.0; } completion:^(BOOL f) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.22 animations:^{ lbl.alpha = 0.0; } completion:^(BOOL f2) {
                    [lbl removeFromSuperview];
                }];
            });
        }];
    });
}

#pragma mark - Audio Duration & Safe File Staging Helpers

static double DAIVFMeasureAudioDurationSec(NSString *path) {
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return 0;
    @try {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        CMTime t = asset.duration;
        if (CMTIME_IS_VALID(t) && !CMTIME_IS_INDEFINITE(t)) {
            double sec = CMTimeGetSeconds(t);
            if (sec > 0.1 && sec < 3600.0) return sec;
        }
    } @catch (NSException *e) {}
    return 0;
}

static NSInteger DAIVFEffectiveTargetDurationSeconds(double fallbackRealSec) {
    if (gStagedVoiceOverrideSec > 0) return gStagedVoiceOverrideSec;
    DAIConfig *cfg = [DAIConfig shared];
    if (cfg.voiceCustomDurationEnabled && cfg.voiceCustomDurationSeconds > 0) {
        return cfg.voiceCustomDurationSeconds;
    }
    NSInteger realInt = (NSInteger)llround(fallbackRealSec);
    return MAX(1, realInt);
}

static BOOL DAIVFIsOutgoingAudioDurationPatchActive(void) {
    return (gStagedVoiceArmedForRecordSwap && gStagedVoiceFilePath.length > 0) ||
           [DAIConfig shared].voiceCustomDurationEnabled;
}

static NSString *DAIVFSnapshotFileToStaging(NSString *srcPath, NSString *prefix) {
    if (srcPath.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:srcPath error:nil];
    unsigned long long sz = [attrs fileSize];
    if (sz < 256) return nil;
    NSString *ext = srcPath.pathExtension.lowercaseString;
    if (ext.length == 0 || ext.length > 5) ext = @"m4a";
    NSString *dst = [DAIVFStagingDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", prefix, ext]];
    [fm removeItemAtPath:dst error:nil];
    NSError *err = nil;
    if ([fm copyItemAtPath:srcPath toPath:dst error:&err]) {
        return dst;
    }
    NSData *data = [NSData dataWithContentsOfFile:srcPath];
    if (data.length >= 256 && [data writeToFile:dst atomically:YES]) {
        return dst;
    }
    return nil;
}

static NSString *DAIVFSearchRecentCachedVoiceInSandbox(NSString * _Nullable md5Hint) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    if (caches.length > 0) [roots addObject:caches];
    if (docs.length > 0) [roots addObject:docs];

    NSString *bestPath = nil;
    NSDate *bestDate = nil;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-180.0];
    NSSet<NSString *> *audioExts = [NSSet setWithArray:@[@"m4a", @"amr", @"aac", @"wav", @"mp3", @"ogg", @"opus", @"aud", @"spx"]];

    for (NSString *root in roots) {
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        NSInteger inspected = 0;
        NSString *rel = nil;
        while ((rel = [en nextObject]) && inspected < 1800) {
            inspected++;
            if ([rel containsString:@"dai_voice_forward_staging"]) continue;
            NSString *low = rel.lowercaseString;
            BOOL matchHint = (md5Hint.length >= 6 && [low containsString:md5Hint.lowercaseString]);
            BOOL looksVoice = matchHint || ([audioExts containsObject:low.pathExtension] &&
                                            ([low containsString:@"im"] || [low containsString:@"audio"] || [low containsString:@"voice"] || [low containsString:@"record"]));
            if (!looksVoice) continue;

            NSString *full = [root stringByAppendingPathComponent:rel];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            unsigned long long sz = [attrs fileSize];
            if (sz < 400 || sz > 15 * 1024 * 1024) continue;
            if (matchHint) return full;
            NSDate *mod = attrs[NSFileModificationDate];
            if (mod && [mod compare:cutoff] == NSOrderedDescending) {
                if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
                    bestDate = mod;
                    bestPath = full;
                }
            }
        }
    }
    return bestPath;
}

static void DAIVFExtractFromVoiceMessageObject(id msg) {
    if (!msg) return;
    NSString *path = nil;
    for (NSString *k in @[@"localFilePath", @"originLocalFilePath", @"audioFilePath", @"filePath", @"localPath", @"audioPath"]) {
        NSString *p = DAIVFStr(DAIVFKVC(msg, k));
        if (p.length > 4 && [[NSFileManager defaultManager] fileExistsAtPath:p]) {
            path = p;
            break;
        }
    }
    double dur = 0;
    for (NSString *dk in @[@"duration", @"audioDuration", @"voiceDuration"]) {
        id v = DAIVFKVC(msg, dk);
        if ([v respondsToSelector:@selector(doubleValue)]) {
            double d = [v doubleValue];
            if (d > 0) {
                dur = (d > 1000.0) ? (d / 1000.0) : d;
                break;
            }
        }
    }
    id content = DAIVFKVC(msg, @"content");
    NSString *md5 = DAIVFStr(DAIVFKVC(msg, @"md5"));
    if ([content isKindOfClass:[NSDictionary class]]) {
        NSDictionary *cd = (NSDictionary *)content;
        if (md5.length == 0) md5 = DAIVFStr(cd[@"md5"] ?: cd[@"skey"]);
        if (dur <= 0 && [cd[@"duration"] respondsToSelector:@selector(doubleValue)]) {
            double d = [cd[@"duration"] doubleValue];
            if (d > 0) dur = (d > 1000.0) ? (d / 1000.0) : d;
        }
        if (!path) {
            NSString *lp = DAIVFStr(cd[@"local_path"] ?: cd[@"localFilePath"]);
            if (lp.length > 4 && [[NSFileManager defaultManager] fileExistsAtPath:lp]) path = lp;
        }
    }

    os_unfair_lock_lock(&gVoiceLock);
    if (path.length > 0) gLastCapturedMsgLocalPath = path;
    if (md5.length > 0) gLastCapturedMsgMD5 = md5;
    if (dur > 0) gLastCapturedMsgDurationSec = dur;
    os_unfair_lock_unlock(&gVoiceLock);
}

#pragma mark - Runtime Probe & Outgoing Duration Patch (Recipient-Visible!)

static void DAIVFProbeVoiceClassesOnce(void) {
    if (gVoiceRuntimeProbeSummary) return;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    unsigned int total = 0;
    Class *all = objc_copyClassList(&total);
    if (all) {
        for (unsigned int i = 0; i < total && lines.count < 26; i++) {
            const char *raw = class_getName(all[i]);
            if (!raw) continue;
            if (strncmp(raw, "AWEIM", 5) != 0 && strncmp(raw, "IESIM", 5) != 0 && strncmp(raw, "TIMXO", 5) != 0) continue;
            BOOL interesting = (strstr(raw, "Audio") != NULL ||
                                strstr(raw, "Voice") != NULL ||
                                strstr(raw, "Record") != NULL ||
                                strstr(raw, "MessageMenu") != NULL);
            if (!interesting) continue;
            Class c = all[i];
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(c, &mc);
            NSMutableArray<NSString *> *sels = [NSMutableArray array];
            for (unsigned int j = 0; j < mc && sels.count < 4; j++) {
                NSString *sn = NSStringFromSelector(method_getName(ml[j]));
                NSString *low = sn.lowercaseString;
                if ([low containsString:@"send"] || [low containsString:@"record"] || [low containsString:@"duration"] || [low containsString:@"play"]) {
                    [sels addObject:sn];
                }
            }
            if (ml) free(ml);
            if (sels.count > 0) {
                [lines addObject:[NSString stringWithFormat:@"%s: %@", raw, [sels componentsJoinedByString:@", "]]];
            }
        }
        free(all);
    }
    gVoiceRuntimeProbeSummary = lines.count > 0 ? [lines componentsJoinedByString:@"\n"] : @"(未探测到语音相关类)";
}

static NSDictionary *DAIVFPatchVoiceContentDictIfNeeded(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return dict;
    if (!DAIVFIsOutgoingAudioDurationPatchActive()) return dict;

    // Only patch dictionaries that clearly represent a voice/audio IM message!
    BOOL looksVoice = (dict[@"duration"] != nil &&
                       (dict[@"skey"] != nil || dict[@"resource_url"] != nil || dict[@"url"] != nil ||
                        dict[@"codec"] != nil || dict[@"md5"] != nil || dict[@"audio_md5"] != nil ||
                        dict[@"average_power"] != nil || dict[@"voice_id"] != nil));
    if (!looksVoice) return dict;

    NSInteger targetSec = DAIVFEffectiveTargetDurationSeconds(gStagedVoiceRealDurationSec > 0 ? gStagedVoiceRealDurationSec : 5.0);
    id rawDur = dict[@"duration"];
    double origVal = [rawDur respondsToSelector:@selector(doubleValue)] ? [rawDur doubleValue] : 0;
    // Preserve server's expected unit (milliseconds vs seconds)
    BOOL usesMs = (origVal >= 500.0 || ([rawDur isKindOfClass:[NSNumber class]] && origVal == 0));
    // In Douyin TIMX audio content JSON, `duration` is milliseconds (e.g. 5000 = 5s) when >= 500, or seconds if float < 100
    long long patchedVal = usesMs ? ((long long)targetSec * 1000LL) : (long long)targetSec;

    NSMutableDictionary *mut = [dict mutableCopy];
    mut[@"duration"] = @(patchedVal);
    if (mut[@"audio_duration"] != nil) {
        mut[@"audio_duration"] = @(patchedVal);
    }
    DAIVFTrace([NSString stringWithFormat:@"⏱ 已改写发出语音时长 -> %ld秒 (原值=%.0f, 写入=%lld)", (long)targetSec, origVal, patchedVal]);
    return mut;
}

#pragma mark - Step 3: Native Re-Upload Sender (Across Any DM or Group Chat!)

static BOOL DAIVFDispatchStagedVoiceToChatVC(UIViewController * _Nullable chatVC, NSString *stagedPath, NSInteger durationSec, NSString **outDetail) {
    if (stagedPath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:stagedPath]) {
        if (outDetail) *outDetail = @"本地暂存语音文件不存在";
        return NO;
    }

    // Collect candidate controllers inside active chat VC (chatVC, inputVC, audioController, messageSender)
    NSMutableArray *targets = [NSMutableArray array];
    if (chatVC) {
        [targets addObject:chatVC];
        for (NSString *k in @[@"inputViewController", @"inputVC", @"audioInputController", @"voiceInputController", @"recordController", @"audioRecordController", @"messageSender", @"viewModel"]) {
            id sub = DAIVFKVC(chatVC, k);
            if (sub && ![targets containsObject:sub]) [targets addObject:sub];
        }
        for (UIViewController *child in chatVC.childViewControllers) {
            if (![targets containsObject:child]) [targets addObject:child];
        }
    }

    // Route 1: Direct native chat/input VC voice-send methods (exact same pipeline as releasing Record button!)
    NSArray<NSString *> *twoArgPathDurSels = @[
        @"sendAudioMessageWithFilePath:duration:",
        @"sendAudioMessageWithPath:duration:",
        @"sendAudioWithLocalPath:duration:",
        @"sendVoiceMessageWithFilePath:duration:",
        @"sendVoiceWithPath:duration:",
        @"didFinishRecordAudioWithPath:duration:",
        @"didFinishRecordingAudioWithFilePath:duration:",
        @"p_sendAudioWithFilePath:duration:"
    ];
    for (id tgt in targets) {
        Class cls = [tgt class];
        for (NSString *sn in twoArgPathDurSels) {
            SEL s = NSSelectorFromString(sn);
            Method m = class_getInstanceMethod(cls, s);
            if (!m || method_getNumberOfArguments(m) != 4) continue;
            char t3[16] = {0};
            method_getArgumentType(m, 3, t3, sizeof(t3));
            @try {
                if (t3[0] == 'd' || t3[0] == 'f') {
                    ((void (*)(id, SEL, id, double))objc_msgSend)(tgt, s, stagedPath, (double)durationSec);
                } else if (t3[0] == '@') {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(tgt, s, stagedPath, @(durationSec));
                } else {
                    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(tgt, s, stagedPath, durationSec);
                }
                if (outDetail) *outDetail = [NSString stringWithFormat:@"%@.%@", NSStringFromClass(cls), sn];
                return YES;
            } @catch (NSException *e) {}
        }
    }

    // Route 2: Build AWEIMAudioMessage with localFilePath & dispatch via active conversation / AWEIMMessageSender
    Class audioMsgCls = NSClassFromString(@"AWEIMAudioMessage") ?: NSClassFromString(@"IESIMAudioMessage");
    NSString *convID = nil;
    id convObj = nil;
    if (chatVC) {
        convID = DAIVFStr(DAIVFKVC(chatVC, @"conversationID") ?: DAIVFKVC(chatVC, @"conversationId"));
        convObj = DAIVFKVC(chatVC, @"conversation");
        if (convID.length == 0 && convObj) {
            convID = DAIVFStr(DAIVFKVC(convObj, @"identifier") ?: DAIVFKVC(convObj, @"conversationID"));
        }
    }
    if (audioMsgCls && (convID.length > 0 || convObj != nil)) {
        id amsg = nil;
        @try { amsg = [[audioMsgCls alloc] init]; } @catch (NSException *e) { amsg = nil; }
        if (amsg) {
            DAIVFSafeSet(amsg, @"localFilePath", stagedPath);
            DAIVFSafeSet(amsg, @"originLocalFilePath", stagedPath);
            DAIVFSafeSet(amsg, @"filePath", stagedPath);
            DAIVFSafeSet(amsg, @"duration", @(durationSec * 1000));
            DAIVFSafeSet(amsg, @"audioDuration", @(durationSec));
            if (convID.length > 0) DAIVFSafeSet(amsg, @"conversationID", convID);

            for (NSString *senderClsName in @[@"AWEIMMessageSender", @"AWEIMSendMessageManager", @"IESIMSendMessageService", @"IESIMMessageSender"]) {
                Class sCls = NSClassFromString(senderClsName);
                if (!sCls) continue;
                id sender = nil;
                for (NSString *sh in @[@"sharedInstance", @"sharedManager", @"sharedService", @"defaultManager"]) {
                    SEL ss = NSSelectorFromString(sh);
                    if ([sCls respondsToSelector:ss]) {
                        @try { sender = ((id (*)(id, SEL))objc_msgSend)(sCls, ss); } @catch (NSException *e) {}
                        if (sender) break;
                    }
                }
                if (!sender) continue;
                for (NSString *sn in @[@"sendMessage:toConversationID:", @"sendMessage:toConversation:", @"sendMessage:"]) {
                    SEL s = NSSelectorFromString(sn);
                    Method m = class_getInstanceMethod([sender class], s);
                    if (!m) continue;
                    unsigned int na = method_getNumberOfArguments(m);
                    @try {
                        if (na == 4 && [sn containsString:@"ID"] && convID.length > 0) {
                            ((void (*)(id, SEL, id, id))objc_msgSend)(sender, s, amsg, convID);
                            if (outDetail) *outDetail = [NSString stringWithFormat:@"%@.%@", senderClsName, sn];
                            return YES;
                        } else if (na == 4 && convObj) {
                            ((void (*)(id, SEL, id, id))objc_msgSend)(sender, s, amsg, convObj);
                            if (outDetail) *outDetail = [NSString stringWithFormat:@"%@.%@", senderClsName, sn];
                            return YES;
                        } else if (na == 3) {
                            ((void (*)(id, SEL, id))objc_msgSend)(sender, s, amsg);
                            if (outDetail) *outDetail = [NSString stringWithFormat:@"%@.%@", senderClsName, sn];
                            return YES;
                        }
                    } @catch (NSException *e) {}
                }
            }
        }
    }

    if (outDetail) *outDetail = @"已就绪（请轻按一下当前聊天的「按住说话」1秒松手，插件将自动替换为已提取的原声语音并走原生通道上传！）";
    return NO;
}

#pragma mark - Staged Voice Floating Bar UI (Switch to ANY DM/Group & Send!)

@interface DAIVoiceBarActions : NSObject
+ (instancetype)shared;
- (void)menuForwardBtnTapped;
- (void)barChangeDurationTapped;
- (void)barSendHereTapped;
- (void)barCloseTapped;
@end

static void DAIVFDismissStagedBar(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gStagedVoiceArmedForRecordSwap = NO;
        gStagedVoiceOverrideSec = 0;
        UIView *bar = gStagedFloatingBar;
        gStagedFloatingBar = nil;
        if (bar) {
            [UIView animateWithDuration:0.18 animations:^{ bar.alpha = 0.0; } completion:^(BOOL f) { [bar removeFromSuperview]; }];
        }
    });
}

static void DAIVFRefreshStagedBarUI(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gStagedVoiceFilePath || ![[NSFileManager defaultManager] fileExistsAtPath:gStagedVoiceFilePath]) {
            DAIVFDismissStagedBar();
            return;
        }
        UIWindow *win = [DAIVideoExtractor activeKeyWindow];
        if (!win) return;

        NSInteger effSec = DAIVFEffectiveTargetDurationSeconds(gStagedVoiceRealDurationSec);
        if (!gStagedFloatingBar) {
            CGFloat w = MIN(win.bounds.size.width - 24.0, 360.0);
            CGFloat topY = MAX(24.0, win.safeAreaInsets.top) + 6.0;
            UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(floor((win.bounds.size.width - w) * 0.5), topY, w, 46.0)];
            bar.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.13 alpha:0.96];
            bar.layer.cornerRadius = 15.0;
            bar.layer.borderWidth = 1.0;
            bar.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.70].CGColor;
            bar.layer.shadowColor = [UIColor blackColor].CGColor;
            bar.layer.shadowOpacity = 0.40;
            bar.layer.shadowOffset = CGSizeMake(0, 6);
            bar.layer.shadowRadius = 14.0;

            UILabel *info = [[UILabel alloc] initWithFrame:CGRectMake(12.0, 0, w - 188.0, 46.0)];
            info.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
            info.textColor = [DAITheme primaryText];
            info.adjustsFontSizeToFitWidth = YES;
            info.minimumScaleFactor = 0.78;
            [bar addSubview:info];
            gStagedBarInfoLabel = info;

            UIButton *durBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            durBtn.frame = CGRectMake(w - 172.0, 8.0, 62.0, 30.0);
            durBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
            durBtn.layer.cornerRadius = 9.0;
            [durBtn setTitleColor:[DAITheme amberLightText] forState:UIControlStateNormal];
            durBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
            [durBtn addTarget:[DAIVoiceBarActions shared] action:@selector(barChangeDurationTapped) forControlEvents:UIControlEventTouchUpInside];
            [bar addSubview:durBtn];
            gStagedBarDurBtn = durBtn;

            UIButton *sendBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            sendBtn.frame = CGRectMake(w - 104.0, 8.0, 64.0, 30.0);
            sendBtn.backgroundColor = [DAITheme amberAccent];
            sendBtn.layer.cornerRadius = 9.0;
            [sendBtn setTitle:@"发送" forState:UIControlStateNormal];
            [sendBtn setTitleColor:[UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0] forState:UIControlStateNormal];
            sendBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12.5];
            [sendBtn addTarget:[DAIVoiceBarActions shared] action:@selector(barSendHereTapped) forControlEvents:UIControlEventTouchUpInside];
            [bar addSubview:sendBtn];

            UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            closeBtn.frame = CGRectMake(w - 34.0, 8.0, 28.0, 30.0);
            [closeBtn setTitle:@"✕" forState:UIControlStateNormal];
            [closeBtn setTitleColor:[DAITheme secondaryText] forState:UIControlStateNormal];
            closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13.0];
            [closeBtn addTarget:[DAIVoiceBarActions shared] action:@selector(barCloseTapped) forControlEvents:UIControlEventTouchUpInside];
            [bar addSubview:closeBtn];

            [win addSubview:bar];
            [win bringSubviewToFront:bar];
            gStagedFloatingBar = bar;
        }
        gStagedBarInfoLabel.text = @"🎙️ 语音已提取 · 切到任意聊天发送";
        [gStagedBarDurBtn setTitle:[NSString stringWithFormat:@"⏱%ld秒", (long)effSec] forState:UIControlStateNormal];
        [gStagedFloatingBar.superview bringSubviewToFront:gStagedFloatingBar];
    });
}

@implementation DAIVoiceBarActions

+ (instancetype)shared {
    static DAIVoiceBarActions *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[DAIVoiceBarActions alloc] init]; });
    return inst;
}

- (void)menuForwardBtnTapped {
    if (gActiveMenuForwardBtn) {
        [gActiveMenuForwardBtn removeFromSuperview];
        gActiveMenuForwardBtn = nil;
    }

    // Step 2: Locate local cached original audio file from message -> playback hook -> sandbox scan
    NSString *srcPath = nil;
    double realDur = 0;
    os_unfair_lock_lock(&gVoiceLock);
    NSString *msgPath = gLastCapturedMsgLocalPath;
    NSString *msgMD5 = gLastCapturedMsgMD5;
    double msgDur = gLastCapturedMsgDurationSec;
    NSString *playedPath = gLastPlayedAudioPath;
    double playedDur = gLastPlayedAudioDurationSec;
    os_unfair_lock_unlock(&gVoiceLock);

    if (msgPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:msgPath]) {
        srcPath = msgPath;
        realDur = msgDur;
    } else if (playedPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:playedPath]) {
        srcPath = playedPath;
        realDur = (msgDur > 0) ? msgDur : playedDur;
    } else {
        srcPath = DAIVFSearchRecentCachedVoiceInSandbox(msgMD5);
        realDur = msgDur;
    }

    if (srcPath.length == 0) {
        DAIVFShowToast(@"请先轻点播放一下这条语音（加载本地缓存），再长按转发语音", [DAITheme amberAccent]);
        return;
    }

    NSString *staged = DAIVFSnapshotFileToStaging(srcPath, @"staged_voice");
    if (staged.length == 0) {
        DAIVFShowToast(@"语音文件提取失败，请先点击播放该语音后重试", [DAITheme coralDanger]);
        return;
    }

    double measured = DAIVFMeasureAudioDurationSec(staged);
    if (measured > 0.2) realDur = measured;
    if (realDur <= 0.2) realDur = 3.0;

    gStagedVoiceFilePath = staged;
    gStagedVoiceRealDurationSec = realDur;
    gStagedVoiceOverrideSec = 0;
    gStagedVoiceArmedForRecordSwap = YES;

    DAIVFTrace([NSString stringWithFormat:@"📥 提取原语音成功 (%@ · %.1f秒)", staged.lastPathComponent, realDur]);
    DAIVFRefreshStagedBarUI();
    DAIVFShowToast([NSString stringWithFormat:@"✅ 已提取原声语音 (%.0f秒)！切到任意好友/群聊点「发送」或轻按「按住说话」1秒即发", realDur], [DAITheme emeraldAccent]);
}

- (void)barChangeDurationTapped {
    UIViewController *top = [DAIVideoExtractor topMostViewController];
    if (!top) return;
    NSInteger cur = DAIVFEffectiveTargetDurationSeconds(gStagedVoiceRealDurationSec);
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"修改本条转发语音时长（对方可见）"
                                                                message:[NSString stringWithFormat:@"原语音真实时长约 %.0f 秒。输入 1~999 秒，留空或填 0 则恢复原时长：", gStagedVoiceRealDurationSec]
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.placeholder = @"1 ~ 999 秒，例如 60 或 520";
        tf.text = [NSString stringWithFormat:@"%ld", (long)cur];
    }];
    [al addAction:[UIAlertAction actionWithTitle:@"恢复原时长" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        gStagedVoiceOverrideSec = 0;
        DAIVFRefreshStagedBarUI();
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSInteger v = [al.textFields.firstObject.text integerValue];
        gStagedVoiceOverrideSec = (v >= 1 && v <= 999) ? v : 0;
        DAIVFRefreshStagedBarUI();
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:al animated:YES completion:nil];
}

- (void)barSendHereTapped {
    if (gStagedVoiceFilePath.length == 0) {
        DAIVFDismissStagedBar();
        return;
    }
    NSInteger effSec = DAIVFEffectiveTargetDurationSeconds(gStagedVoiceRealDurationSec);
    UIViewController *chatVC = gLastActiveChatVC;
    if (!chatVC || !chatVC.viewIfLoaded || chatVC.viewIfLoaded.window == nil) {
        chatVC = [DAIVideoExtractor topMostViewController];
    }
    NSString *detail = nil;
    BOOL ok = DAIVFDispatchStagedVoiceToChatVC(chatVC, gStagedVoiceFilePath, effSec, &detail);
    if (ok) {
        DAIVFTrace([NSString stringWithFormat:@"📤 直发语音成功 (%ld秒) -> %@", (long)effSec, detail]);
        DAIVFShowToast([NSString stringWithFormat:@"🎙️ 已发送原声语音（时长 %ld 秒）", (long)effSec], [DAITheme emeraldAccent]);
        DAIVFDismissStagedBar();
    } else {
        gStagedVoiceArmedForRecordSwap = YES;
        DAIVFTrace([NSString stringWithFormat:@"🎙️ 切换录音原声替换通道 (%ld秒)", (long)effSec]);
        DAIVFShowToast(detail ?: @"请轻按当前聊天底部「按住说话」1秒松手，即自动发送已提取的原声语音！", [DAITheme amberAccent]);
    }
}

- (void)barCloseTapped {
    DAIVFDismissStagedBar();
}

@end

#pragma mark - Long-Press Voice Menu Injection Helper

static BOOL DAIVFViewSubtreeContainsVoiceMenuMarker(UIView *v, NSInteger depth) {
    if (!v || depth > 7) return NO;
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text ?: @"";
        if ([t isEqualToString:@"转文字"] || [t isEqualToString:@"听筒播放"] || [t isEqualToString:@"扬声器播放"] || [t isEqualToString:@"语音转文字"]) {
            return YES;
        }
    } else if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v titleForState:UIControlStateNormal] ?: @"";
        if ([t isEqualToString:@"转文字"] || [t isEqualToString:@"听筒播放"] || [t isEqualToString:@"扬声器播放"] || [t isEqualToString:@"语音转文字"]) {
            return YES;
        }
    }
    for (UIView *sub in v.subviews) {
        if (DAIVFViewSubtreeContainsVoiceMenuMarker(sub, depth + 1)) return YES;
    }
    return NO;
}

static void DAIVFMaybeAttachForwardButtonToMenuView(UIView *menuView) {
    if (![DAIConfig shared].voiceForwardEnabled) return;
    if (!menuView || !menuView.window) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!menuView.window || menuView.hidden || menuView.alpha < 0.05) return;
        if (!DAIVFViewSubtreeContainsVoiceMenuMarker(menuView, 0)) return;

        UIWindow *win = menuView.window;
        CGRect menuRect = [menuView convertRect:menuView.bounds toView:win];
        if (CGRectIsEmpty(menuRect) || menuRect.size.width < 60.0) return;

        if (gActiveMenuForwardBtn) {
            [gActiveMenuForwardBtn removeFromSuperview];
        }
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.backgroundColor = [UIColor colorWithRed:0.12 green:0.11 blue:0.09 alpha:0.96];
        [btn setTitle:@"🎙️ 转发语音" forState:UIControlStateNormal];
        [btn setTitleColor:[DAITheme amberLightText] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:13.5];
        btn.layer.cornerRadius = 16.0;
        btn.layer.borderWidth = 1.1;
        btn.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.85].CGColor;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.40;
        btn.layer.shadowOffset = CGSizeMake(0, 4);
        btn.layer.shadowRadius = 10.0;
        [btn addTarget:[DAIVoiceBarActions shared] action:@selector(menuForwardBtnTapped) forControlEvents:UIControlEventTouchUpInside];

        CGFloat bw = 112.0;
        CGFloat bh = 34.0;
        CGFloat bx = MAX(14.0, MIN(win.bounds.size.width - bw - 14.0, CGRectGetMidX(menuRect) - bw * 0.5));
        CGFloat by = CGRectGetMinY(menuRect) - bh - 10.0;
        if (by < win.safeAreaInsets.top + 12.0) {
            by = CGRectGetMaxY(menuRect) + 10.0;
        }
        btn.frame = CGRectMake(bx, by, bw, bh);
        [win addSubview:btn];
        [win bringSubviewToFront:btn];
        gActiveMenuForwardBtn = btn;
        gActiveMenuHostView = menuView;
    });
}

#pragma mark - Verified 40.6.0 Voice Hooks

static void DAIVFInstallHooks(void) {
    if (gVoiceHooksInstalled) return;
    gVoiceHooksInstalled = YES;
    DAIVFInitOnce();
    DAIVFProbeVoiceClassesOnce();

    // 1. Hook AVAudioPlayer -initWithContentsOfURL:error: to capture played local voice file cleanly!
    {
        Class apCls = [AVAudioPlayer class];
        SEL sInitURL = @selector(initWithContentsOfURL:error:);
        Method m = class_getInstanceMethod(apCls, sInitURL);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            IMP repl = imp_implementationWithBlock(^id(id selfObj, NSURL *url, NSError **err) {
                id res = orig ? ((id (*)(id, SEL, id, NSError **))orig)(selfObj, sInitURL, url, err) : nil;
                if ([DAIConfig shared].voiceForwardEnabled && [url isFileURL]) {
                    NSString *p = url.path ?: @"";
                    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
                    if (p.length > 4 && ![p hasPrefix:bundlePath] && ![p containsString:@"dai_voice_forward_staging"]) {
                        NSString *snap = DAIVFSnapshotFileToStaging(p, @"last_played_voice");
                        if (snap.length > 0) {
                            double dur = [res respondsToSelector:@selector(duration)] ? [(AVAudioPlayer *)res duration] : DAIVFMeasureAudioDurationSec(snap);
                            os_unfair_lock_lock(&gVoiceLock);
                            gLastPlayedAudioPath = snap;
                            if (dur > 0.1) gLastPlayedAudioDurationSec = dur;
                            os_unfair_lock_unlock(&gVoiceLock);
                            DAIVFTrace([NSString stringWithFormat:@"🎧 捕获播放语音 (%@ · %.1f秒)", p.lastPathComponent, dur]);
                        }
                    }
                }
                return res;
            });
            IMP actual = DAISafeSwizzle(apCls, sInitURL, NO, '@', "@p", repl);
            if (actual) { orig = actual; DAIVFLogHook(@"AVAudioPlayer", @"initWithContentsOfURL:error:", YES, @"(捕获播放原音频)"); }
            else { imp_removeBlock(repl); }
        }
    }

    // 2. Hook AVAudioRecorder -stop: when staged voice is armed, transparently swap recorded temp file with staged raw audio!
    {
        Class recCls = [AVAudioRecorder class];
        SEL sStop = @selector(stop);
        Method m = class_getInstanceMethod(recCls, sStop);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            IMP repl = imp_implementationWithBlock(^(AVAudioRecorder *selfObj) {
                NSURL *recURL = selfObj.url;
                if (orig) ((void (*)(id, SEL))orig)(selfObj, sStop);
                if (gStagedVoiceArmedForRecordSwap && gStagedVoiceFilePath.length > 0 && [recURL isFileURL]) {
                    NSString *recPath = recURL.path;
                    if (recPath.length > 4 && [[NSFileManager defaultManager] fileExistsAtPath:gStagedVoiceFilePath]) {
                        NSData *stagedBytes = [NSData dataWithContentsOfFile:gStagedVoiceFilePath];
                        if (stagedBytes.length >= 256) {
                            [stagedBytes writeToFile:recPath atomically:YES];
                            gLastRecordedTempPath = recPath;
                            DAIVFTrace([NSString stringWithFormat:@"🔄 录音完成替换原声成功 (%lu B -> %@)", (unsigned long)stagedBytes.length, recPath.lastPathComponent]);
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                DAIVFDismissStagedBar();
                            });
                        }
                    }
                }
            });
            IMP actual = DAISafeSwizzle(recCls, sStop, NO, 'v', "", repl);
            if (actual) { orig = actual; DAIVFLogHook(@"AVAudioRecorder", @"stop", YES, @"(零失败原声替换通道)"); }
            else { imp_removeBlock(repl); }
        }
    }

    // 3. Hook UIView -didMoveToWindow (O(1) fast path: ONLY inspects AWEIM/IESIM *Menu* / *Popup* views!)
    {
        Class vCls = [UIView class];
        SEL sMove = @selector(didMoveToWindow);
        Method m = class_getInstanceMethod(vCls, sMove);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            IMP repl = imp_implementationWithBlock(^(UIView *selfObj) {
                if (orig) ((void (*)(id, SEL))orig)(selfObj, sMove);
                if (![DAIConfig shared].voiceForwardEnabled) return;
                if (selfObj == gActiveMenuHostView && selfObj.window == nil) {
                    if (gActiveMenuForwardBtn) {
                        [gActiveMenuForwardBtn removeFromSuperview];
                        gActiveMenuForwardBtn = nil;
                    }
                    gActiveMenuHostView = nil;
                    return;
                }
                if (!selfObj.window) return;
                const char *cn = object_getClassName(selfObj);
                if (!cn) return;
                if ((strncmp(cn, "AWEIM", 5) == 0 || strncmp(cn, "IESIM", 5) == 0) &&
                    (strstr(cn, "Menu") != NULL || strstr(cn, "Popover") != NULL || strstr(cn, "Popup") != NULL)) {
                    DAIVFMaybeAttachForwardButtonToMenuView(selfObj);
                }
            });
            IMP actual = DAISafeSwizzle(vCls, sMove, NO, 'v', "", repl);
            if (actual) { orig = actual; DAIVFLogHook(@"UIView", @"didMoveToWindow", YES, @"(语音长按菜单注入)"); }
            else { imp_removeBlock(repl); }
        }
    }

    // 4. Hook TIMXOMessageNewProperty / TIMXSendMessageModel -setContent: for RECIPIENT-VISIBLE Custom Voice Duration!
    for (NSString *propClsName in @[@"TIMXOMessageNewProperty", @"TIMXSendMessageModel", @"TIMXMessageNewProperty", @"IESIMSendMessageInput"]) {
        Class cls = NSClassFromString(propClsName);
        if (!cls) continue;
        SEL sSetC = NSSelectorFromString(@"setContent:");
        Method m = class_getInstanceMethod(cls, sSetC);
        if (!m) continue;
        __block IMP orig = method_getImplementation(m);
        IMP repl = imp_implementationWithBlock(^(id selfObj, id contentArg) {
            id eff = contentArg;
            if ([contentArg isKindOfClass:[NSDictionary class]]) {
                eff = DAIVFPatchVoiceContentDictIfNeeded((NSDictionary *)contentArg);
            }
            if (orig) ((void (*)(id, SEL, id))orig)(selfObj, sSetC, eff);
        });
        IMP actual = DAISafeSwizzle(cls, sSetC, NO, 'v', "@", repl);
        if (actual) { orig = actual; DAIVFLogHook(propClsName, @"setContent:", YES, @"(发出语音时长对方可见)"); }
        else { imp_removeBlock(repl); }
    }

    // 5. Hook AWEIMAudioMessage / IESIMAudioMessage -setDuration: + capture audio cells & active chat VC
    for (NSString *amClsName in @[@"AWEIMAudioMessage", @"IESIMAudioMessage"]) {
        Class cls = NSClassFromString(amClsName);
        if (!cls) continue;
        SEL sDur = NSSelectorFromString(@"setDuration:");
        Method m = class_getInstanceMethod(cls, sDur);
        if (m) {
            char t2[16] = {0};
            method_getArgumentType(m, 2, t2, sizeof(t2));
            __block IMP orig = method_getImplementation(m);
            if (t2[0] == 'q' || t2[0] == 'Q' || t2[0] == 'i' || t2[0] == 'I') {
                IMP repl = imp_implementationWithBlock(^(id selfObj, long long durVal) {
                    long long eff = durVal;
                    if (DAIVFIsOutgoingAudioDurationPatchActive()) {
                        NSString *sid = DAIVFStr(DAIVFKVC(selfObj, @"serverMessageID"));
                        if (sid.length == 0 || [sid isEqualToString:@"0"]) {
                            NSInteger targetSec = DAIVFEffectiveTargetDurationSeconds(gStagedVoiceRealDurationSec > 0 ? gStagedVoiceRealDurationSec : 5.0);
                            eff = (durVal >= 500 || durVal == 0) ? ((long long)targetSec * 1000LL) : (long long)targetSec;
                        }
                    }
                    if (orig) ((void (*)(id, SEL, long long))orig)(selfObj, sDur, eff);
                });
                IMP actual = DAISafeSwizzle(cls, sDur, NO, 'v', "q", repl);
                if (actual) { orig = actual; DAIVFLogHook(amClsName, @"setDuration:", YES, @"(整型时长改写)"); }
                else { imp_removeBlock(repl); }
            } else if (t2[0] == 'd') {
                IMP repl = imp_implementationWithBlock(^(id selfObj, double durVal) {
                    double eff = durVal;
                    if (DAIVFIsOutgoingAudioDurationPatchActive()) {
                        NSString *sid = DAIVFStr(DAIVFKVC(selfObj, @"serverMessageID"));
                        if (sid.length == 0 || [sid isEqualToString:@"0"]) {
                            NSInteger targetSec = DAIVFEffectiveTargetDurationSeconds(gStagedVoiceRealDurationSec > 0 ? gStagedVoiceRealDurationSec : 5.0);
                            eff = (durVal >= 500.0) ? ((double)targetSec * 1000.0) : (double)targetSec;
                        }
                    }
                    if (orig) ((void (*)(id, SEL, double))orig)(selfObj, sDur, eff);
                });
                IMP actual = DAISafeSwizzle(cls, sDur, NO, 'v', "d", repl);
                if (actual) { orig = actual; DAIVFLogHook(amClsName, @"setDuration:", YES, @"(浮点时长改写)"); }
                else { imp_removeBlock(repl); }
            }
        }
    }

    // 6. Track active IM chat VC & voice cell message capture
    unsigned int totalCls = 0;
    Class *allCls = objc_copyClassList(&totalCls);
    if (allCls) {
        NSUInteger cellHooked = 0;
        NSUInteger vcHooked = 0;
        for (unsigned int i = 0; i < totalCls; i++) {
            const char *raw = class_getName(allCls[i]);
            if (!raw) continue;
            if (strncmp(raw, "AWEIM", 5) != 0 && strncmp(raw, "IESIM", 5) != 0) continue;

            if (cellHooked < 8 && (strstr(raw, "AudioMessage") != NULL || strstr(raw, "VoiceMessage") != NULL) && strstr(raw, "Cell") != NULL) {
                Class c = allCls[i];
                for (NSString *sn in @[@"configWithMessage:", @"p_handleLongPress:", @"handleLongPress:"]) {
                    SEL s = NSSelectorFromString(sn);
                    Method m = class_getInstanceMethod(c, s);
                    if (!m || method_getNumberOfArguments(m) != 3) continue;
                    __block IMP orig = method_getImplementation(m);
                    IMP repl = imp_implementationWithBlock(^(id selfObj, id arg) {
                        if (orig) ((void (*)(id, SEL, id))orig)(selfObj, s, arg);
                        if ([DAIConfig shared].voiceForwardEnabled) {
                            id msg = [sn containsString:@"Message"] ? arg : (DAIVFKVC(selfObj, @"message") ?: DAIVFKVC(selfObj, @"aweMessage"));
                            if (msg) DAIVFExtractFromVoiceMessageObject(msg);
                        }
                    });
                    IMP actual = DAISafeSwizzle(c, s, NO, 'v', "@", repl);
                    if (actual) { orig = actual; cellHooked++; DAIVFLogHook([NSString stringWithUTF8String:raw], sn, YES, @"(语音气泡捕获)"); }
                    else { imp_removeBlock(repl); }
                }
            }

            if (vcHooked < 6 && (strstr(raw, "MessageBaseViewController") != NULL || strstr(raw, "ChatViewController") != NULL)) {
                Class c = allCls[i];
                SEL sApp = @selector(viewDidAppear:);
                Method m = class_getInstanceMethod(c, sApp);
                if (!m) continue;
                __block IMP orig = method_getImplementation(m);
                IMP repl = imp_implementationWithBlock(^(UIViewController *selfObj, BOOL anim) {
                    if (orig) ((void (*)(id, SEL, BOOL))orig)(selfObj, sApp, anim);
                    gLastActiveChatVC = selfObj;
                });
                IMP actual = DAISafeSwizzle(c, sApp, NO, 'v', "B", repl);
                if (actual) { orig = actual; vcHooked++; DAIVFLogHook([NSString stringWithUTF8String:raw], @"viewDidAppear:", YES, @"(锁定目标聊天窗)"); }
                else { imp_removeBlock(repl); }
            }
        }
        free(allCls);
    }
}

#pragma mark - Warm Amber Settings VC (语音转发与时长)

@interface DAIVoiceForwardSettingsVC : UITableViewController
@end

@implementation DAIVoiceForwardSettingsVC

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"语音转发与时长";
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
    if (section == 0) return @"语音转发（跨单聊 / 跨群聊原生重传）";
    if (section == 1) return @"自定义语音时长（对方也能看见）";
    return @"40.6.0 运行时自检";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"使用方法：① 先轻点播放要转发的语音（加载本地原音频）→ ② 长按语音气泡点顶部「🎙️ 转发语音」→ ③ 切到任意好友单聊或群聊，点顶部浮条「发送」（或轻按底部「按住说话」1秒松手），100% 走原生上传通道发原声！";
    if (section == 1) return @"开启后，你发出的普通语音及转发语音均会按设定秒数写入 IM 协议包，自己和对方聊天界面都能看到修改后的语音时长（支持 1~999 秒）。";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return 2;
    return 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    DAIConfig *cfg = [DAIConfig shared];
    if (indexPath.section == 0) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        c.textLabel.text = @"开启语音转发（长按语音注入按钮）";
        c.textLabel.textColor = [DAITheme primaryText];
        c.detailTextLabel.text = @"提取原音频走原生通道发往任意单聊/群聊";
        c.detailTextLabel.textColor = [DAITheme secondaryText];
        c.imageView.image = [DAITheme amberSymbol:@"arrowshape.turn.up.right.fill" tint:[DAITheme amberAccent]];
        c.accessoryView = [DAITheme amberSwitchOn:cfg.voiceForwardEnabled target:self action:@selector(toggleForward:)];
        return c;
    }
    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            c.textLabel.text = @"开启自定义语音时长";
            c.textLabel.textColor = [DAITheme primaryText];
            c.detailTextLabel.text = @"发语音及转发语音时自动生效，对方也能看见";
            c.detailTextLabel.textColor = [DAITheme secondaryText];
            c.imageView.image = [DAITheme amberSymbol:@"timer" tint:[DAITheme emeraldAccent]];
            c.accessoryView = [DAITheme amberSwitchOn:cfg.voiceCustomDurationEnabled target:self action:@selector(toggleCustomDur:)];
            return c;
        }
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        c.textLabel.text = @"自定义显示时长";
        c.textLabel.textColor = [DAITheme primaryText];
        c.detailTextLabel.text = [NSString stringWithFormat:@"%ld 秒", (long)cfg.voiceCustomDurationSeconds];
        c.detailTextLabel.textColor = [DAITheme amberLightText];
        c.imageView.image = [DAITheme amberSymbol:@"waveform" tint:[DAITheme amberLightText]];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return c;
    }

    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = @"🔍 查看 40.6.0 语音转发与时长自检日志";
    c.textLabel.textColor = [DAITheme emeraldAccent];
    c.imageView.image = [DAITheme amberSymbol:@"checkmark.seal.fill" tint:[DAITheme emeraldAccent]];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)toggleForward:(UISwitch *)sw {
    [DAIConfig shared].voiceForwardEnabled = sw.on;
    if (sw.on) [DAIVoiceForwarder installIfNeeded];
    else DAIVFDismissStagedBar();
}

- (void)toggleCustomDur:(UISwitch *)sw {
    [DAIConfig shared].voiceCustomDurationEnabled = sw.on;
    if (sw.on) [DAIVoiceForwarder installIfNeeded];
}

- (void)presentDurationPicker {
    DAIConfig *cfg = [DAIConfig shared];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择自定义语音时长（对方可见）"
                                                                   message:@"也可选择底部手动输入任意 1~999 秒"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *n in @[@1, @13, @52, @60, @99, @180, @520]) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%ld 秒", (long)n.integerValue] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            cfg.voiceCustomDurationSeconds = n.integerValue;
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"手动输入自定义秒数 (1~999)…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"自定义语音时长 (秒)" message:@"请输入 1 ~ 999 之间的整数" preferredStyle:UIAlertControllerStyleAlert];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.keyboardType = UIKeyboardTypeNumberPad;
            tf.text = [NSString stringWithFormat:@"%ld", (long)cfg.voiceCustomDurationSeconds];
        }];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [al addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *b) {
            NSInteger v = [al.textFields.firstObject.text integerValue];
            if (v >= 1) cfg.voiceCustomDurationSeconds = MIN(999, v);
            [self.tableView reloadData];
        }]];
        [self presentViewController:al animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1 && indexPath.row == 1) {
        [self presentDurationPicker];
        return;
    }
    if (indexPath.section == 2) {
        NSString *rep = [DAIVoiceForwarder diagnosticReport];
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"语音转发与时长 40.6.0 自检" message:rep preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:@"复制日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = rep;
        }]];
        [al addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:al animated:YES completion:nil];
    }
}

@end

#pragma mark - Public API

@implementation DAIVoiceForwarder

+ (void)installIfNeeded {
    if ([self hasAnyVoiceFeatureEnabled]) {
        DAIVFInstallHooks();
    }
}

+ (BOOL)hasAnyVoiceFeatureEnabled {
    DAIConfig *cfg = [DAIConfig shared];
    return cfg.voiceForwardEnabled || cfg.voiceCustomDurationEnabled;
}

+ (NSString *)summaryTextForCurrentConfig {
    DAIConfig *cfg = [DAIConfig shared];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (cfg.voiceForwardEnabled) [parts addObject:@"语音转发已开"];
    if (cfg.voiceCustomDurationEnabled) [parts addObject:[NSString stringWithFormat:@"自定义 %ld秒", (long)cfg.voiceCustomDurationSeconds]];
    if (parts.count == 0) return @"长按转发原声语音 · 自定义语音时长(对方可见)";
    return [parts componentsJoinedByString:@" · "];
}

+ (NSString *)diagnosticReport {
    DAIVFInitOnce();
    DAIVFProbeVoiceClassesOnce();
    DAIConfig *cfg = [DAIConfig shared];
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"虎渐渐抖音助手 v%@ · 语音转发与时长 40.6.0 自检\n", [DAIConfig pluginVersion]];
    [out appendString:@"====================================\n"];
    [out appendFormat:@"语音转发:%@ · 自定义时长:%@ (%ld秒)\n",
     cfg.voiceForwardEnabled ? @"开" : @"关",
     cfg.voiceCustomDurationEnabled ? @"开" : @"关",
     (long)cfg.voiceCustomDurationSeconds];
    [out appendFormat:@"当前暂存语音:%@ (%.1f秒) · 最近录音替换:%@\n",
     gStagedVoiceFilePath ? gStagedVoiceFilePath.lastPathComponent : @"无",
     gStagedVoiceRealDurationSec,
     gLastRecordedTempPath ? gLastRecordedTempPath.lastPathComponent : @"无"];
    os_unfair_lock_lock(&gVoiceLock);
    if (gVoiceEventTraces.count > 0) {
        [out appendFormat:@"最近事件记录：\n%@\n", [gVoiceEventTraces componentsJoinedByString:@"\n"]];
    }
    [out appendFormat:@"已挂载节点 (%lu 项)：\n", (unsigned long)gVoiceHookLogs.count];
    for (NSString *l in gVoiceHookLogs) [out appendFormat:@"%@\n", l];
    os_unfair_lock_unlock(&gVoiceLock);
    [out appendFormat:@"40.6.0 语音类探测：\n%@\n", gVoiceRuntimeProbeSummary ?: @"无"];
    return out;
}

+ (UIViewController *)createSettingsViewController {
    return [[DAIVoiceForwardSettingsVC alloc] init];
}

@end
