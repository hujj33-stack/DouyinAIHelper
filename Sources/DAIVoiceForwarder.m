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
static BOOL gStagedVoiceArmedForRecordSwap = NO;

// Floating UI overlays
static __weak UIButton *gActiveMenuForwardBtn = nil;
static __weak UIView *gActiveMenuTriggerLabel = nil;
static __weak UIView *gStagedFloatingBar = nil;
static __weak UILabel *gStagedBarInfoLabel = nil;
static __weak UIViewController *gLastActiveChatVC = nil;
static NSString *gLastRecordedTempPath = nil;
static NSString *gLastMenuContainerClass = nil;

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

static BOOL DAIVFFileHasAudioMagicBytes(NSString *path) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    NSData *head = [fh readDataOfLength:16];
    [fh closeFile];
    if (head.length < 8) return NO;
    const unsigned char *b = (const unsigned char *)head.bytes;
    // #!AMR, OggS, RIFF, ID3, ftyp (at offset 4), ADTS AAC (FF F1 / FF F9), MP3 (FF FB)
    if (memcmp(b, "#!AMR", 5) == 0) return YES;
    if (memcmp(b, "OggS", 4) == 0) return YES;
    if (memcmp(b, "RIFF", 4) == 0) return YES;
    if (memcmp(b, "ID3", 3) == 0) return YES;
    if (head.length >= 8 && memcmp(b + 4, "ftyp", 4) == 0) return YES;
    if (b[0] == 0xFF && (b[1] == 0xF1 || b[1] == 0xF9 || b[1] == 0xFB || b[1] == 0xF3)) return YES;
    return NO;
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
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-300.0];
    NSSet<NSString *> *audioExts = [NSSet setWithArray:@[@"m4a", @"amr", @"aac", @"wav", @"mp3", @"ogg", @"opus", @"aud", @"spx"]];

    for (NSString *root in roots) {
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        NSInteger inspected = 0;
        NSString *rel = nil;
        while ((rel = [en nextObject]) && inspected < 2600) {
            inspected++;
            if ([rel containsString:@"dai_voice_forward_staging"]) continue;
            NSString *low = rel.lowercaseString;
            BOOL matchHint = (md5Hint.length >= 6 && [low containsString:md5Hint.lowercaseString]);
            BOOL extMatch = [audioExts containsObject:low.pathExtension];
            BOOL dirLooksVoice = ([low containsString:@"im"] || [low containsString:@"audio"] || [low containsString:@"voice"] || [low containsString:@"timx"]);
            if (!matchHint && !extMatch && !dirLooksVoice) continue;

            NSString *full = [root stringByAppendingPathComponent:rel];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if ([attrs[NSFileType] isEqualToString:NSFileTypeDirectory]) continue;
            unsigned long long sz = [attrs fileSize];
            if (sz < 400 || sz > 15 * 1024 * 1024) continue;
            if (matchHint) return full;

            NSDate *mod = attrs[NSFileModificationDate];
            if (mod && [mod compare:cutoff] == NSOrderedDescending) {
                if (extMatch || DAIVFFileHasAudioMagicBytes(full)) {
                    if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
                        bestDate = mod;
                        bestPath = full;
                    }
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
                if ([low containsString:@"send"] || [low containsString:@"record"] || [low containsString:@"play"]) {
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

#pragma mark - Step 3: Native Re-Upload Sender (Across Any DM or Group Chat!)

static BOOL DAIVFDispatchStagedVoiceToChatVC(UIViewController * _Nullable chatVC, NSString *stagedPath, NSInteger durationSec, NSString **outDetail) {
    if (stagedPath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:stagedPath]) {
        if (outDetail) *outDetail = @"本地暂存语音文件不存在";
        return NO;
    }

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

    // Route 1: Direct native chat/input VC voice-send methods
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

    // Route 2: Build AWEIMAudioMessage with localFilePath & dispatch via AWEIMSendMessageController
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

            Class sendCtrlCls = NSClassFromString(@"AWEIMSendMessageController");
            if (sendCtrlCls) {
                id ctrl = nil;
                for (NSString *sh in @[@"sharedInstance", @"sharedController", @"defaultController"]) {
                    SEL ss = NSSelectorFromString(sh);
                    if ([sendCtrlCls respondsToSelector:ss]) {
                        @try { ctrl = ((id (*)(id, SEL))objc_msgSend)(sendCtrlCls, ss); } @catch (NSException *e) {}
                        if (ctrl) break;
                    }
                }
                if (!ctrl) {
                    @try { ctrl = [[sendCtrlCls alloc] init]; } @catch (NSException *e) {}
                }
                if (ctrl) {
                    SEL sConv = NSSelectorFromString(@"sendMessage:conversation:forwardMessage:mentionUsers:");
                    if (convObj && [ctrl respondsToSelector:sConv]) {
                        @try {
                            id r = ((id (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(ctrl, sConv, amsg, convObj, NO, nil);
                            if (r) {
                                if (outDetail) *outDetail = @"AWEIMSendMessageController.sendMessage:conversation:...";
                                return YES;
                            }
                        } @catch (NSException *e) {}
                    }
                    SEL s1 = NSSelectorFromString(@"sendMessage:");
                    if ([ctrl respondsToSelector:s1]) {
                        @try {
                            id r = ((id (*)(id, SEL, id))objc_msgSend)(ctrl, s1, amsg);
                            if (r) {
                                if (outDetail) *outDetail = @"AWEIMSendMessageController.sendMessage:";
                                return YES;
                            }
                        } @catch (NSException *e) {}
                    }
                }
            }
        }
    }

    if (outDetail) *outDetail = @"已就绪：轻按一下当前聊天的「按住说话」1秒松手，插件将自动替换为已提取的原声语音并走原生通道上传！";
    return NO;
}

#pragma mark - Staged Voice Floating Bar UI (Switch to ANY DM/Group & Send!)

@interface DAIVoiceBarActions : NSObject
+ (instancetype)shared;
- (void)menuForwardBtnTapped;
- (void)barSendHereTapped;
- (void)barCloseTapped;
@end

static void DAIVFDismissStagedBar(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gStagedVoiceArmedForRecordSwap = NO;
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

        NSInteger realSec = MAX(1, (NSInteger)llround(gStagedVoiceRealDurationSec));
        if (!gStagedFloatingBar) {
            CGFloat w = MIN(win.bounds.size.width - 24.0, 356.0);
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

            UILabel *info = [[UILabel alloc] initWithFrame:CGRectMake(14.0, 0, w - 126.0, 46.0)];
            info.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
            info.textColor = [DAITheme primaryText];
            info.adjustsFontSizeToFitWidth = YES;
            info.minimumScaleFactor = 0.78;
            [bar addSubview:info];
            gStagedBarInfoLabel = info;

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
        gStagedBarInfoLabel.text = [NSString stringWithFormat:@"🎙️ 已提取语音 (%ld秒) · 切到任意聊天发送", (long)realSec];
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
    gStagedVoiceArmedForRecordSwap = YES;

    DAIVFTrace([NSString stringWithFormat:@"📥 提取原语音成功 (%@ · %.1f秒)", staged.lastPathComponent, realDur]);
    DAIVFRefreshStagedBarUI();
    DAIVFShowToast([NSString stringWithFormat:@"✅ 已提取原声语音 (%.0f秒)！切到任意好友/群聊点「发送」或轻按「按住说话」1秒即发", realDur], [DAITheme emeraldAccent]);
}

- (void)barSendHereTapped {
    if (gStagedVoiceFilePath.length == 0) {
        DAIVFDismissStagedBar();
        return;
    }
    NSInteger realSec = MAX(1, (NSInteger)llround(gStagedVoiceRealDurationSec));
    UIViewController *chatVC = gLastActiveChatVC;
    if (!chatVC || !chatVC.viewIfLoaded || chatVC.viewIfLoaded.window == nil) {
        chatVC = [DAIVideoExtractor topMostViewController];
    }
    NSString *detail = nil;
    BOOL ok = DAIVFDispatchStagedVoiceToChatVC(chatVC, gStagedVoiceFilePath, realSec, &detail);
    if (ok) {
        DAIVFTrace([NSString stringWithFormat:@"📤 直发语音成功 (%ld秒) -> %@", (long)realSec, detail]);
        DAIVFShowToast([NSString stringWithFormat:@"🎙️ 已发送原声语音（%ld 秒）", (long)realSec], [DAITheme emeraldAccent]);
        DAIVFDismissStagedBar();
    } else {
        gStagedVoiceArmedForRecordSwap = YES;
        DAIVFTrace([NSString stringWithFormat:@"🎙️ 切换录音原声替换通道 (%ld秒)", (long)realSec]);
        DAIVFShowToast(detail ?: @"请轻按当前聊天底部「按住说话」1秒松手，即自动发送已提取的原声语音！", [DAITheme amberAccent]);
    }
}

- (void)barCloseTapped {
    DAIVFDismissStagedBar();
}

@end

#pragma mark - Long-Press Voice Menu Injection Helper (Class-Name Independent!)

static UIView *DAIVFFindPopupBubbleContainerFromLabel(UIView *label, UIWindow *win) {
    UIView *best = label;
    UIView *cur = label.superview;
    CGFloat maxW = win.bounds.size.width - 6.0;
    NSInteger hops = 0;
    while (cur && cur != win && hops < 10) {
        CGRect r = [cur convertRect:cur.bounds toView:win];
        if (r.size.width >= 150.0 && r.size.width <= maxW && r.size.height >= 44.0 && r.size.height <= 360.0) {
            best = cur;
        }
        cur = cur.superview;
        hops++;
    }
    return best;
}

static void DAIVFAttachForwardButtonNearVoiceMenuLabel(UILabel *triggerLbl) {
    if (![DAIConfig shared].voiceForwardEnabled) return;
    if (!triggerLbl || !triggerLbl.window) return;
    __weak UILabel *wLbl = triggerLbl;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UILabel *lbl = wLbl;
        if (!lbl || !lbl.window || lbl.hidden || lbl.alpha < 0.05) return;
        UIWindow *win = lbl.window;
        UIView *popup = DAIVFFindPopupBubbleContainerFromLabel(lbl, win);
        CGRect menuRect = [popup convertRect:popup.bounds toView:win];
        if (CGRectIsEmpty(menuRect) || menuRect.size.width < 40.0) return;

        gLastMenuContainerClass = NSStringFromClass([popup class]);

        if (gActiveMenuForwardBtn) {
            [gActiveMenuForwardBtn removeFromSuperview];
        }
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.backgroundColor = [UIColor colorWithRed:0.12 green:0.11 blue:0.09 alpha:0.97];
        [btn setTitle:@"🎙️ 转发语音" forState:UIControlStateNormal];
        [btn setTitleColor:[DAITheme amberLightText] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:13.5];
        btn.layer.cornerRadius = 17.0;
        btn.layer.borderWidth = 1.1;
        btn.layer.borderColor = [[DAITheme amberAccent] colorWithAlphaComponent:0.88].CGColor;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.42;
        btn.layer.shadowOffset = CGSizeMake(0, 4);
        btn.layer.shadowRadius = 10.0;
        [btn addTarget:[DAIVoiceBarActions shared] action:@selector(menuForwardBtnTapped) forControlEvents:UIControlEventTouchUpInside];

        CGFloat bw = 116.0;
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
        gActiveMenuTriggerLabel = lbl;
    });
}

#pragma mark - Verified 40.6.0 Voice Hooks

static void DAIVFInstallHooks(void) {
    if (gVoiceHooksInstalled) return;
    gVoiceHooksInstalled = YES;
    DAIVFInitOnce();
    DAIVFProbeVoiceClassesOnce();

    // 1. Hook AVAudioPlayer -initWithContentsOfURL:error: to capture played local voice file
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

    // 2. Hook AVAudioRecorder -stop: when staged voice is armed, transparently swap recorded temp file with staged raw audio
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
            if (actual) { orig = actual; DAIVFLogHook(@"AVAudioRecorder", @"stop", YES, @"(原声替换上传通道)"); }
            else { imp_removeBlock(repl); }
        }
    }

    // 1b. Hook AVURLAsset -initWithURL:options: (covers AVPlayer/TTAudioEngine local voice playback!)
    {
        Class assetCls = [AVURLAsset class];
        SEL sAsset = @selector(initWithURL:options:);
        Method m = class_getInstanceMethod(assetCls, sAsset);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            IMP repl = imp_implementationWithBlock(^id(id selfObj, NSURL *url, NSDictionary *opts) {
                id res = orig ? ((id (*)(id, SEL, id, id))orig)(selfObj, sAsset, url, opts) : nil;
                if ([DAIConfig shared].voiceForwardEnabled && [url isFileURL]) {
                    NSString *p = url.path ?: @"";
                    NSString *low = p.lowercaseString;
                    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
                    if (p.length > 4 && ![p hasPrefix:bundlePath] && ![p containsString:@"dai_voice_forward_staging"] &&
                        ([low containsString:@"audio"] || [low containsString:@"voice"] || [low containsString:@"im"] || [low hasSuffix:@".amr"] || [low hasSuffix:@".m4a"] || [low hasSuffix:@".ogg"])) {
                        NSString *snap = DAIVFSnapshotFileToStaging(p, @"last_played_voice");
                        if (snap.length > 0) {
                            double dur = DAIVFMeasureAudioDurationSec(snap);
                            os_unfair_lock_lock(&gVoiceLock);
                            gLastPlayedAudioPath = snap;
                            if (dur > 0.1) gLastPlayedAudioDurationSec = dur;
                            os_unfair_lock_unlock(&gVoiceLock);
                            DAIVFTrace([NSString stringWithFormat:@"🎧 AVURLAsset捕获语音 (%@ · %.1f秒)", p.lastPathComponent, dur]);
                        }
                    }
                }
                return res;
            });
            IMP actual = DAISafeSwizzle(assetCls, sAsset, NO, '@', "@@", repl);
            if (actual) { orig = actual; DAIVFLogHook(@"AVURLAsset", @"initWithURL:options:", YES, @"(多引擎音频捕获)"); }
            else { imp_removeBlock(repl); }
        }
    }

    // 3. Hook UILabel -didMoveToWindow (100% class-name independent! Triggers directly on "转文字" / "听筒播放" menu label!)
    {
        Class lblCls = [UILabel class];
        SEL sMove = @selector(didMoveToWindow);
        Method m = class_getInstanceMethod(lblCls, sMove);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            IMP repl = imp_implementationWithBlock(^(UILabel *selfObj) {
                if (orig) ((void (*)(id, SEL))orig)(selfObj, sMove);
                if (![DAIConfig shared].voiceForwardEnabled) return;
                if (selfObj == gActiveMenuTriggerLabel && selfObj.window == nil) {
                    if (gActiveMenuForwardBtn) {
                        [gActiveMenuForwardBtn removeFromSuperview];
                        gActiveMenuForwardBtn = nil;
                    }
                    gActiveMenuTriggerLabel = nil;
                    return;
                }
                if (!selfObj.window) return;
                NSString *t = selfObj.text;
                if (t.length >= 3 && t.length <= 5 &&
                    ([t isEqualToString:@"转文字"] || [t isEqualToString:@"听筒播放"] || [t isEqualToString:@"扬声器播放"] || [t isEqualToString:@"语音转文字"])) {
                    DAIVFAttachForwardButtonNearVoiceMenuLabel(selfObj);
                }
            });
            IMP actual = DAISafeSwizzle(lblCls, sMove, NO, 'v', "", repl);
            if (actual) { orig = actual; DAIVFLogHook(@"UILabel", @"didMoveToWindow", YES, @"(长按转文字菜单精准锚定)"); }
            else { imp_removeBlock(repl); }
        }
        SEL sSetText = @selector(setText:);
        Method mTxt = class_getInstanceMethod(lblCls, sSetText);
        if (mTxt) {
            __block IMP origT = method_getImplementation(mTxt);
            IMP replT = imp_implementationWithBlock(^(UILabel *selfObj, NSString *text) {
                if (origT) ((void (*)(id, SEL, id))origT)(selfObj, sSetText, text);
                if (![DAIConfig shared].voiceForwardEnabled) return;
                if ([text isKindOfClass:[NSString class]] && text.length >= 3 && text.length <= 5 && selfObj.window != nil) {
                    if ([text isEqualToString:@"转文字"] || [text isEqualToString:@"听筒播放"] ||
                        [text isEqualToString:@"扬声器播放"] || [text isEqualToString:@"语音转文字"]) {
                        DAIVFAttachForwardButtonNearVoiceMenuLabel(selfObj);
                    }
                }
            });
            IMP actual = DAISafeSwizzle(lblCls, sSetText, NO, 'v', "@", replT);
            if (actual) { origT = actual; DAIVFLogHook(@"UILabel", @"setText:", YES, @"(复用菜单兜底锚定)"); }
            else { imp_removeBlock(replT); }
        }
    }

    // 4. Track active IM chat VC & voice cell message capture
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

#pragma mark - Warm Amber Settings VC (语音转发)

@interface DAIVoiceForwardSettingsVC : UITableViewController
@end

@implementation DAIVoiceForwardSettingsVC

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"语音转发";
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

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"语音转发（跨单聊 / 跨群聊原生重传）" : @"40.6.0 运行时自检";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"使用方法：① 先轻点播放要转发的语音（加载本地原音频）→ ② 长按语音气泡点顶部「🎙️ 转发语音」→ ③ 切到任意好友单聊或群聊，点顶部浮条「发送」（或轻按底部「按住说话」1秒松手），100% 走原生上传通道发原声！";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return 1; }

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

    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = @"🔍 查看 40.6.0 语音转发自检日志";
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

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        NSString *rep = [DAIVoiceForwarder diagnosticReport];
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"语音转发 40.6.0 自检" message:rep preferredStyle:UIAlertControllerStyleAlert];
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
    return [DAIConfig shared].voiceForwardEnabled;
}

+ (NSString *)summaryTextForCurrentConfig {
    return [DAIConfig shared].voiceForwardEnabled ? @"已开启 · 长按语音转发原声" : @"长按转发原声语音（跨单聊/群聊）";
}

+ (NSString *)diagnosticReport {
    DAIVFInitOnce();
    DAIVFProbeVoiceClassesOnce();
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"虎渐渐抖音助手 v%@ · 语音转发 40.6.0 自检\n", [DAIConfig pluginVersion]];
    [out appendString:@"====================================\n"];
    [out appendFormat:@"语音转发开关：%@ · 菜单容器：%@\n",
     [DAIConfig shared].voiceForwardEnabled ? @"开" : @"关",
     gLastMenuContainerClass ?: @"尚未长按语音"];
    [out appendFormat:@"当前暂存语音：%@ (%.1f秒) · 最近录音替换：%@\n",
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
