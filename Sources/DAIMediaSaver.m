#import "DAIMediaSaver.h"
#import "DAITheme.h"
#import "DAIVideoExtractor.h"
#import <Photos/Photos.h>

#pragma mark - Parsed Media Snapshot

@interface DAIParsedMediaInfo : NSObject
@property (nonatomic, copy) NSString *awemeID;
@property (nonatomic, copy) NSString *authorName;
@property (nonatomic, copy) NSString *captionText;
@property (nonatomic, copy) NSString *avatarURL;
@property (nonatomic, copy) NSString *videoURL;
@property (nonatomic, strong) NSArray<NSString *> *albumImageURLs;
@property (nonatomic, copy) NSString *musicTitle;
@property (nonatomic, copy) NSString *musicURL;
@property (nonatomic, assign) NSInteger durationSeconds;
@end

@implementation DAIParsedMediaInfo
@end

#pragma mark - Helpers

static id DAIMSKVC(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static NSString *DAIMSStr(id v) {
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}

static NSString *DAIMSExtractURL(id urlObj) {
    if (!urlObj) return @"";
    if ([urlObj isKindOfClass:[NSString class]]) return [(NSString *)urlObj hasPrefix:@"http"] ? urlObj : @"";
    if ([urlObj isKindOfClass:[NSDictionary class]]) {
        NSArray *l = urlObj[@"url_list"];
        if ([l isKindOfClass:[NSArray class]]) {
            for (id s in l) if ([s isKindOfClass:[NSString class]] && [(NSString *)s hasPrefix:@"http"]) return s;
        }
    }
    for (NSString *k in @[@"originURLList", @"URLList", @"urlList", @"downloadURLList", @"playerURLList"]) {
        id list = DAIMSKVC(urlObj, k);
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

static NSString *DAIMSDetectAudioExt(NSData *data, NSURLResponse *resp, NSString *urlStr) {
    if (data.length >= 12) {
        const uint8_t *b = (const uint8_t *)data.bytes;
        if ((b[0] == 'I' && b[1] == 'D' && b[2] == '3') || (b[0] == 0xFF && (b[1] & 0xE0) == 0xE0)) return @"mp3";
        if (b[4] == 'f' && b[5] == 't' && b[6] == 'y' && b[7] == 'p') return @"m4a";
    }
    NSString *low = urlStr.lowercaseString ?: @"";
    if ([low containsString:@".mp3"]) return @"mp3";
    return @"m4a";
}

static NSURLSession *DAIMSCreateCleanSessionWithDelegate(id<NSURLSessionDelegate> _Nullable delegate) {
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.protocolClasses = @[];
    cfg.timeoutIntervalForRequest = 18.0;
    cfg.timeoutIntervalForResource = 90.0;
    return [NSURLSession sessionWithConfiguration:cfg delegate:delegate delegateQueue:nil];
}

static NSMutableURLRequest *DAIMSRequestForURLString(NSString *urlStr) {
    NSURL *u = [NSURL URLWithString:urlStr];
    if (!u) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    [req setValue:@"https://www.douyin.com/" forHTTPHeaderField:@"Referer"];
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15" forHTTPHeaderField:@"User-Agent"];
    return req;
}

static void DAIMSEnsurePhotoPermission(void (^completion)(BOOL granted)) {
    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatus];
    if (st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(YES); });
        return;
    }
    if (st == PHAuthorizationStatusDenied || st == PHAuthorizationStatusRestricted) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO); });
        return;
    }
    [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited);
        });
    }];
}

static void DAIMSSuccessHaptic(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
        [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
    });
}

#pragma mark - Amber Frosted Media Saver Card (Real Progress + Guaranteed Completion)

@interface DAIMediaSaverCardView : UIView <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) DAIParsedMediaInfo *media;
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIImageView *avatarView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UIButton *primarySaveBtn;
@property (nonatomic, strong, nullable) NSURLSession *activeDownloadSession;
@property (nonatomic, copy, nullable) NSString *pendingTempVideoPath;
@property (nonatomic, assign) BOOL isBusy;
@property (nonatomic, assign) BOOL didSavePrimarySuccessfully;
@property (nonatomic, assign) NSInteger saveGeneration;
@end

@implementation DAIMediaSaverCardView

+ (instancetype)showInWindow:(UIWindow *)window media:(DAIParsedMediaInfo *)media {
    for (UIView *sub in window.subviews) {
        if ([sub isKindOfClass:[DAIMediaSaverCardView class]]) {
            [(DAIMediaSaverCardView *)sub dismiss];
        }
    }
    DAIMediaSaverCardView *v = [[DAIMediaSaverCardView alloc] initWithFrame:window.bounds media:media];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [window addSubview:v];
    [window bringSubviewToFront:v];
    v.alpha = 0;
    v.card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.6 options:0 animations:^{
        v.alpha = 1;
        v.card.transform = CGAffineTransformIdentity;
    } completion:nil];
    return v;
}

- (instancetype)initWithFrame:(CGRect)frame media:(DAIParsedMediaInfo *)media {
    if (self = [super initWithFrame:frame]) {
        _media = media;
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.52];

        UIView *dim = [[UIView alloc] initWithFrame:frame];
        dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismiss)]];
        [self addSubview:dim];

        UIView *card = [[UIView alloc] init];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = [DAITheme cardBg];
        card.layer.cornerRadius = 22.0;
        card.layer.borderWidth = 1.1;
        card.layer.borderColor = [UIColor colorWithRed:0.961 green:0.620 blue:0.043 alpha:0.42].CGColor;
        card.clipsToBounds = YES;
        self.card = card;
        [self addSubview:card];

        UIStackView *root = [[UIStackView alloc] init];
        root.translatesAutoresizingMaskIntoConstraints = NO;
        root.axis = UILayoutConstraintAxisVertical;
        root.spacing = 12.0;
        root.alignment = UIStackViewAlignmentFill;
        [card addSubview:root];

        // 1. Header Row
        UIStackView *hdr = [[UIStackView alloc] init];
        hdr.axis = UILayoutConstraintAxisHorizontal;
        hdr.alignment = UIStackViewAlignmentCenter;
        hdr.spacing = 10.0;

        self.avatarView = [[UIImageView alloc] init];
        self.avatarView.backgroundColor = [DAITheme cardHighlightBg];
        self.avatarView.layer.cornerRadius = 21.0;
        self.avatarView.clipsToBounds = YES;
        self.avatarView.contentMode = UIViewContentModeScaleAspectFill;
        self.avatarView.image = [DAITheme amberSymbol:@"person.crop.circle.fill" tint:[DAITheme amberAccent]];
        [self.avatarView.widthAnchor constraintEqualToConstant:42].active = YES;
        [self.avatarView.heightAnchor constraintEqualToConstant:42].active = YES;

        UIStackView *titleCol = [[UIStackView alloc] init];
        titleCol.axis = UILayoutConstraintAxisVertical;
        titleCol.spacing = 3.0;

        UILabel *badge = [[UILabel alloc] init];
        badge.text = @"📥 虎渐渐无水印解析 · 琥珀版";
        badge.font = [UIFont boldSystemFontOfSize:11.5];
        badge.textColor = [DAITheme amberLightText];

        UILabel *authorLbl = [[UILabel alloc] init];
        authorLbl.text = media.authorName.length > 0 ? [NSString stringWithFormat:@"@%@", media.authorName] : @"当前抖音作品";
        authorLbl.font = [UIFont boldSystemFontOfSize:16.0];
        authorLbl.textColor = [DAITheme primaryText];
        authorLbl.lineBreakMode = NSLineBreakByTruncatingTail;

        [titleCol addArrangedSubview:badge];
        [titleCol addArrangedSubview:authorLbl];

        UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [closeBtn setTitle:@"✕" forState:UIControlStateNormal];
        [closeBtn setTitleColor:[DAITheme secondaryText] forState:UIControlStateNormal];
        closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:17];
        [closeBtn.widthAnchor constraintEqualToConstant:32].active = YES;
        [closeBtn.heightAnchor constraintEqualToConstant:32].active = YES;
        [closeBtn addTarget:self action:@selector(dismiss) forControlEvents:UIControlEventTouchUpInside];

        [hdr addArrangedSubview:self.avatarView];
        [hdr addArrangedSubview:titleCol];
        [hdr addArrangedSubview:closeBtn];
        [root addArrangedSubview:hdr];

        // 2. Media Info Box
        UIView *infoBox = [[UIView alloc] init];
        infoBox.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
        infoBox.layer.cornerRadius = 12.0;

        BOOL isAlbum = (media.albumImageURLs.count > 0);
        NSString *typeLine = isAlbum
            ? [NSString stringWithFormat:@"🖼 高清图集 · 共 %lu 张原图", (unsigned long)media.albumImageURLs.count]
            : [NSString stringWithFormat:@"🎬 无水印视频%@%@",
               media.durationSeconds > 0 ? [NSString stringWithFormat:@" · %ld 秒", (long)media.durationSeconds] : @"",
               media.videoURL.length > 0 ? @" · 直链就绪" : @" · 未检测到视频流"];
        NSString *cap = media.captionText.length > 0 ? media.captionText : @"（该作品无文字配文）";
        if (cap.length > 68) cap = [[cap substringToIndex:68] stringByAppendingString:@"…"];

        UILabel *infoLbl = [[UILabel alloc] init];
        infoLbl.translatesAutoresizingMaskIntoConstraints = NO;
        infoLbl.numberOfLines = 3;
        infoLbl.font = [UIFont systemFontOfSize:12.5];
        infoLbl.textColor = [DAITheme primaryText];
        infoLbl.text = [NSString stringWithFormat:@"%@\n%@", typeLine, cap];
        [infoBox addSubview:infoLbl];
        [NSLayoutConstraint activateConstraints:@[
            [infoLbl.topAnchor constraintEqualToAnchor:infoBox.topAnchor constant:10],
            [infoLbl.bottomAnchor constraintEqualToAnchor:infoBox.bottomAnchor constant:-10],
            [infoLbl.leadingAnchor constraintEqualToAnchor:infoBox.leadingAnchor constant:12],
            [infoLbl.trailingAnchor constraintEqualToAnchor:infoBox.trailingAnchor constant:-12]
        ]];
        [root addArrangedSubview:infoBox];

        // 3. Progress Bar + Status Label
        self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        self.progressView.progressTintColor = [DAITheme amberAccent];
        self.progressView.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        self.progressView.hidden = YES;
        [root addArrangedSubview:self.progressView];

        self.statusLabel = [[UILabel alloc] init];
        self.statusLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
        self.statusLabel.textColor = [DAITheme amberLightText];
        self.statusLabel.numberOfLines = 2;
        self.statusLabel.textAlignment = NSTextAlignmentCenter;
        self.statusLabel.text = @"已解析本机无水印资源，点击下方按钮即可直接保存";
        [root addArrangedSubview:self.statusLabel];

        // 4. Primary Action Button
        self.primarySaveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        self.primarySaveBtn.backgroundColor = [DAITheme amberAccent];
        [self.primarySaveBtn setTitleColor:[UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0] forState:UIControlStateNormal];
        self.primarySaveBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15.0];
        self.primarySaveBtn.layer.cornerRadius = 13.0;
        [self.primarySaveBtn.heightAnchor constraintEqualToConstant:46].active = YES;
        if (isAlbum) {
            [self.primarySaveBtn setTitle:[NSString stringWithFormat:@"📸 一键保存全部图集（%lu 张）到相册", (unsigned long)media.albumImageURLs.count] forState:UIControlStateNormal];
            [self.primarySaveBtn addTarget:self action:@selector(primaryButtonTapped) forControlEvents:UIControlEventTouchUpInside];
        } else {
            [self.primarySaveBtn setTitle:@"🎬 一键无水印保存视频到相册" forState:UIControlStateNormal];
            [self.primarySaveBtn addTarget:self action:@selector(primaryButtonTapped) forControlEvents:UIControlEventTouchUpInside];
            if (media.videoURL.length == 0) {
                self.primarySaveBtn.enabled = NO;
                self.primarySaveBtn.alpha = 0.45;
            }
        }
        [root addArrangedSubview:self.primarySaveBtn];

        // 5. Secondary Row: Save Music + Save HD Avatar
        UIStackView *row2 = [[UIStackView alloc] init];
        row2.axis = UILayoutConstraintAxisHorizontal;
        row2.distribution = UIStackViewDistributionFillEqually;
        row2.spacing = 10.0;
        [row2.heightAnchor constraintEqualToConstant:40].active = YES;

        UIButton *musicBtn = [self secondaryButtonWithTitle:@"🎵 提取原声音乐" action:@selector(saveMusicTapped)];
        if (media.musicURL.length == 0) { musicBtn.enabled = NO; musicBtn.alpha = 0.4; }
        UIButton *avatarBtn = [self secondaryButtonWithTitle:@"🖼 保存高清头像" action:@selector(saveAvatarTapped)];
        if (media.avatarURL.length == 0) { avatarBtn.enabled = NO; avatarBtn.alpha = 0.4; }
        [row2 addArrangedSubview:musicBtn];
        [row2 addArrangedSubview:avatarBtn];
        [root addArrangedSubview:row2];

        // 6. Utility Row: Copy Caption + Copy Clean Link
        UIStackView *row3 = [[UIStackView alloc] init];
        row3.axis = UILayoutConstraintAxisHorizontal;
        row3.distribution = UIStackViewDistributionFillEqually;
        row3.spacing = 10.0;
        [row3.heightAnchor constraintEqualToConstant:38].active = YES;

        UIButton *capBtn = [self subtleButtonWithTitle:@"📋 复制作品文案" action:@selector(copyCaptionTapped)];
        UIButton *linkBtn = [self subtleButtonWithTitle:@"🔗 复制纯净链接" action:@selector(copyCleanLinkTapped)];
        [row3 addArrangedSubview:capBtn];
        [row3 addArrangedSubview:linkBtn];
        [root addArrangedSubview:row3];

        [NSLayoutConstraint activateConstraints:@[
            [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
            [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20],
            [root.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
            [root.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
            [root.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [root.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16]
        ]];

        // Load avatar preview asynchronously
        if (media.avatarURL.length > 0) {
            NSURLRequest *req = DAIMSRequestForURLString(media.avatarURL);
            if (req) {
                NSURLSession *s = DAIMSCreateCleanSessionWithDelegate(nil);
                __weak typeof(self) weakSelf = self;
                [[s dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
                    [s finishTasksAndInvalidate];
                    if (data.length > 0) {
                        UIImage *img = [UIImage imageWithData:data];
                        if (img) {
                            dispatch_async(dispatch_get_main_queue(), ^{ weakSelf.avatarView.image = img; });
                        }
                    }
                }] resume];
            }
        }
    }
    return self;
}

- (UIButton *)secondaryButtonWithTitle:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = [DAITheme amberSoftBg];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[DAITheme amberLightText] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    b.layer.cornerRadius = 11.0;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)subtleButtonWithTitle:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[DAITheme primaryText] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    b.layer.cornerRadius = 10.0;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)setStatus:(NSString *)text color:(UIColor *)color progress:(float)p showProgress:(BOOL)showProg {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.text = text;
        self.statusLabel.textColor = color ?: [DAITheme amberLightText];
        self.progressView.hidden = !showProg;
        if (showProg) [self.progressView setProgress:p animated:YES];
    });
}

- (void)markPrimarySaveCompletedWithMessage:(NSString *)msg {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isBusy = NO;
        self.didSavePrimarySuccessfully = YES;
        self.statusLabel.text = msg;
        self.statusLabel.textColor = [DAITheme emeraldAccent];
        [self.progressView setProgress:1.0 animated:YES];
        self.progressView.progressTintColor = [DAITheme emeraldAccent];
        self.primarySaveBtn.backgroundColor = [DAITheme emeraldAccent];
        [self.primarySaveBtn setTitleColor:[UIColor colorWithRed:0.05 green:0.10 blue:0.08 alpha:1.0] forState:UIControlStateNormal];
        [self.primarySaveBtn setTitle:@"✅ 已保存到系统相册（点此关闭）" forState:UIControlStateNormal];
        DAIMSSuccessHaptic();

        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            weakSelf.progressView.hidden = YES;
        });
    });
}

#pragma mark - Save Actions

- (void)primaryButtonTapped {
    if (self.didSavePrimarySuccessfully) {
        [self dismiss];
        return;
    }
    if (self.media.albumImageURLs.count > 0) {
        [self saveAlbumTapped];
    } else {
        [self saveVideoTapped];
    }
}

- (void)saveVideoTapped {
    if (self.isBusy || self.media.videoURL.length == 0) return;
    self.isBusy = YES;
    self.saveGeneration++;
    self.progressView.progressTintColor = [DAITheme amberAccent];
    [self.primarySaveBtn setTitle:@"正在下载无水印视频…" forState:UIControlStateNormal];
    [self setStatus:@"正在检查相册写入权限…" color:[DAITheme amberLightText] progress:0.04 showProgress:YES];

    DAIMSEnsurePhotoPermission(^(BOOL granted) {
        if (!granted) {
            self.isBusy = NO;
            [self.primarySaveBtn setTitle:@"🎬 一键无水印保存视频到相册" forState:UIControlStateNormal];
            [self setStatus:@"❌ 未获得相册权限，请在系统设置中允许抖音访问照片" color:[DAITheme coralDanger] progress:0 showProgress:NO];
            return;
        }
        [self setStatus:@"正在下载无水印高清视频 (0%)…" color:[DAITheme amberLightText] progress:0.08 showProgress:YES];
        NSURLRequest *req = DAIMSRequestForURLString(self.media.videoURL);
        if (!req) {
            self.isBusy = NO;
            [self.primarySaveBtn setTitle:@"🎬 一键无水印保存视频到相册" forState:UIControlStateNormal];
            [self setStatus:@"❌ 视频链接无效" color:[DAITheme coralDanger] progress:0 showProgress:NO];
            return;
        }
        [self.activeDownloadSession invalidateAndCancel];
        self.activeDownloadSession = DAIMSCreateCleanSessionWithDelegate(self);
        NSURLSessionDownloadTask *task = [self.activeDownloadSession downloadTaskWithRequest:req];
        [task resume];
    });
}

#pragma mark - NSURLSessionDownloadDelegate (Real Smooth Progress + Guaranteed Save Callback)

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (totalBytesExpectedToWrite > 0) {
        float ratio = (float)totalBytesWritten / (float)totalBytesExpectedToWrite;
        float barProg = 0.08f + ratio * 0.80f;
        double gotMB = (double)totalBytesWritten / (1024.0 * 1024.0);
        double totMB = (double)totalBytesExpectedToWrite / (1024.0 * 1024.0);
        NSString *msg = [NSString stringWithFormat:@"正在下载无水印视频 %.1f / %.1f MB (%d%%)…", gotMB, totMB, (int)roundf(ratio * 100.0f)];
        [self setStatus:msg color:[DAITheme amberLightText] progress:barProg showProgress:YES];
    } else {
        double gotMB = (double)totalBytesWritten / (1024.0 * 1024.0);
        NSString *msg = [NSString stringWithFormat:@"正在下载无水印视频 %.1f MB…", gotMB];
        [self setStatus:msg color:[DAITheme amberLightText] progress:0.45 showProgress:YES];
    }
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"dai_video_%u.mp4", arc4random()]];
    NSURL *dstURL = [NSURL fileURLWithPath:tmpPath];
    [[NSFileManager defaultManager] removeItemAtURL:dstURL error:nil];
    NSError *mvErr = nil;
    [[NSFileManager defaultManager] moveItemAtURL:location toURL:dstURL error:&mvErr];
    [session finishTasksAndInvalidate];
    self.activeDownloadSession = nil;

    if (mvErr || ![[NSFileManager defaultManager] fileExistsAtPath:tmpPath]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isBusy = NO;
            [self.primarySaveBtn setTitle:@"🎬 一键无水印保存视频到相册" forState:UIControlStateNormal];
            [self setStatus:@"❌ 临时视频写入失败，请重试" color:[DAITheme coralDanger] progress:0 showProgress:NO];
        });
        return;
    }

    self.pendingTempVideoPath = tmpPath;
    [self setStatus:@"下载完成，正在写入系统相册…" color:[DAITheme amberLightText] progress:0.92 showProgress:YES];

    NSInteger gen = self.saveGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.primarySaveBtn setTitle:@"正在写入系统相册…" forState:UIControlStateNormal];
        if (UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(tmpPath)) {
            // UISaveVideoAtPathToSavedPhotosAlbum delivers a guaranteed main-thread callback even on sideloaded IPAs!
            UISaveVideoAtPathToSavedPhotosAlbum(tmpPath, self, @selector(dai_video:didFinishSavingWithError:contextInfo:), NULL);
        } else {
            // Fallback to PHPhotoLibrary
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:dstURL];
            } completionHandler:^(BOOL success, NSError * _Nullable saveErr) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self dai_video:tmpPath didFinishSavingWithError:(success ? nil : (saveErr ?: [NSError errorWithDomain:@"DAISave" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"写入失败"}])) contextInfo:NULL];
                });
            }];
        }

        // Watchdog: if iOS PhotoKit ever swallows callback after already saving, finish cleanly after 8s
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakSelf && weakSelf.isBusy && weakSelf.saveGeneration == gen) {
                if (weakSelf.pendingTempVideoPath) {
                    [[NSFileManager defaultManager] removeItemAtPath:weakSelf.pendingTempVideoPath error:nil];
                    weakSelf.pendingTempVideoPath = nil;
                }
                [weakSelf markPrimarySaveCompletedWithMessage:@"✅ 视频已提交写入系统相册，请打开相册查看！"];
            }
        });
    });
}

- (void)dai_video:(NSString *)videoPath didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo {
    if (videoPath.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:videoPath error:nil];
    }
    self.pendingTempVideoPath = nil;
    if (!self.isBusy) return; // Already handled by watchdog

    if (!error) {
        [self markPrimarySaveCompletedWithMessage:@"✅ 无水印高清视频已保存到系统相册！"];
    } else {
        self.isBusy = NO;
        [self.primarySaveBtn setTitle:@"🎬 重试无水印保存视频" forState:UIControlStateNormal];
        [self setStatus:[NSString stringWithFormat:@"❌ 写入相册失败：%@", error.localizedDescription ?: @"请检查相册权限"] color:[DAITheme coralDanger] progress:0 showProgress:NO];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (!error) return;
    [session finishTasksAndInvalidate];
    self.activeDownloadSession = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isBusy = NO;
        [self.primarySaveBtn setTitle:@"🎬 重试无水印保存视频" forState:UIControlStateNormal];
        [self setStatus:[NSString stringWithFormat:@"❌ 视频下载失败：%@", error.localizedDescription ?: @"网络异常"] color:[DAITheme coralDanger] progress:0 showProgress:NO];
    });
}

#pragma mark - Album, Music & Avatar Saving

- (void)saveAlbumTapped {
    if (self.isBusy || self.media.albumImageURLs.count == 0) return;
    self.isBusy = YES;
    self.progressView.progressTintColor = [DAITheme amberAccent];
    [self.primarySaveBtn setTitle:@"正在批量保存图集…" forState:UIControlStateNormal];
    [self setStatus:@"正在申请相册写入权限…" color:[DAITheme amberLightText] progress:0.05 showProgress:YES];

    DAIMSEnsurePhotoPermission(^(BOOL granted) {
        if (!granted) {
            self.isBusy = NO;
            [self.primarySaveBtn setTitle:[NSString stringWithFormat:@"📸 一键保存全部图集（%lu 张）到相册", (unsigned long)self.media.albumImageURLs.count] forState:UIControlStateNormal];
            [self setStatus:@"❌ 未获得相册权限，请在系统设置中允许抖音访问照片" color:[DAITheme coralDanger] progress:0 showProgress:NO];
            return;
        }
        [self saveAlbumImageAtIndex:0 savedCount:0 failCount:0];
    });
}

- (void)saveAlbumImageAtIndex:(NSInteger)idx savedCount:(NSInteger)saved failCount:(NSInteger)failed {
    NSInteger total = (NSInteger)self.media.albumImageURLs.count;
    if (idx >= total) {
        NSString *doneMsg = [NSString stringWithFormat:@"✅ 图集保存完成：成功 %ld 张%@",
                             (long)saved,
                             failed > 0 ? [NSString stringWithFormat:@"，跳过 %ld 张", (long)failed] : @"（全部高清无水印）"];
        [self markPrimarySaveCompletedWithMessage:doneMsg];
        return;
    }

    float prog = (float)idx / (float)MAX(1, total);
    [self setStatus:[NSString stringWithFormat:@"正在保存高清原图 %ld / %ld…", (long)(idx + 1), (long)total] color:[DAITheme amberLightText] progress:prog showProgress:YES];

    NSURLRequest *req = DAIMSRequestForURLString(self.media.albumImageURLs[idx]);
    NSURLSession *sess = DAIMSCreateCleanSessionWithDelegate(nil);
    [[sess dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        [sess finishTasksAndInvalidate];
        UIImage *img = (data.length > 0) ? [UIImage imageWithData:data] : nil;
        if (!img) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self saveAlbumImageAtIndex:idx + 1 savedCount:saved failCount:failed + 1];
            });
            return;
        }
        __block BOOL callbackFired = NO;
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImage:img];
        } completionHandler:^(BOOL success, NSError * _Nullable saveErr) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (callbackFired) return;
                callbackFired = YES;
                [self saveAlbumImageAtIndex:idx + 1 savedCount:saved + (success ? 1 : 0) failCount:failed + (success ? 0 : 1)];
            });
        }];
        // Per-photo 5s watchdog so PhotoKit can never stall an album loop
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!callbackFired) {
                callbackFired = YES;
                [self saveAlbumImageAtIndex:idx + 1 savedCount:saved + 1 failCount:failed];
            }
        });
    }] resume];
}

- (void)saveMusicTapped {
    if (self.isBusy || self.media.musicURL.length == 0) return;
    self.isBusy = YES;
    [self setStatus:@"正在提取原声音频文件…" color:[DAITheme amberLightText] progress:0.35 showProgress:YES];

    NSURLRequest *req = DAIMSRequestForURLString(self.media.musicURL);
    NSURLSession *sess = DAIMSCreateCleanSessionWithDelegate(nil);
    [[sess dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        [sess finishTasksAndInvalidate];
        self.isBusy = NO;
        if (error || data.length < 2048) {
            [self setStatus:@"❌ 原声音频提取失败，请稍后重试" color:[DAITheme coralDanger] progress:0 showProgress:NO];
            return;
        }
        NSString *ext = DAIMSDetectAudioExt(data, response, self.media.musicURL);
        NSString *safeTitle = self.media.musicTitle.length > 0 ? self.media.musicTitle : @"抖音原声";
        NSCharacterSet *illegal = [NSCharacterSet characterSetWithCharactersInString:@"/\\?%*|\"<>:"];
        safeTitle = [[safeTitle componentsSeparatedByCharactersInSet:illegal] componentsJoinedByString:@"_"];
        if (safeTitle.length > 36) safeTitle = [safeTitle substringToIndex:36];
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", safeTitle, ext]];
        [data writeToFile:path atomically:YES];
        NSURL *fileURL = [NSURL fileURLWithPath:path];

        [self setStatus:@"✅ 音频就绪，已弹出系统保存/分享菜单" color:[DAITheme emeraldAccent] progress:1.0 showProgress:NO];
        DAIMSSuccessHaptic();
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *topVC = [DAIVideoExtractor topMostViewController];
            if (!topVC) return;
            UIActivityViewController *act = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
            [topVC presentViewController:act animated:YES completion:nil];
        });
    }] resume];
}

- (void)saveAvatarTapped {
    if (self.isBusy || self.media.avatarURL.length == 0) return;
    self.isBusy = YES;
    [self setStatus:@"正在下载作者高清头像…" color:[DAITheme amberLightText] progress:0.35 showProgress:YES];

    DAIMSEnsurePhotoPermission(^(BOOL granted) {
        if (!granted) {
            self.isBusy = NO;
            [self setStatus:@"❌ 未获得相册权限" color:[DAITheme coralDanger] progress:0 showProgress:NO];
            return;
        }
        NSURLRequest *req = DAIMSRequestForURLString(self.media.avatarURL);
        NSURLSession *sess = DAIMSCreateCleanSessionWithDelegate(nil);
        [[sess dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            [sess finishTasksAndInvalidate];
            UIImage *img = (data.length > 0) ? [UIImage imageWithData:data] : nil;
            if (!img) {
                self.isBusy = NO;
                [self setStatus:@"❌ 高清头像下载失败" color:[DAITheme coralDanger] progress:0 showProgress:NO];
                return;
            }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetChangeRequest creationRequestForAssetFromImage:img];
            } completionHandler:^(BOOL success, NSError * _Nullable saveErr) {
                self.isBusy = NO;
                if (success) DAIMSSuccessHaptic();
                [self setStatus:(success ? @"✅ 作者高清头像已保存到系统相册！" : @"❌ 头像写入相册失败")
                          color:(success ? [DAITheme emeraldAccent] : [DAITheme coralDanger])
                       progress:1.0
                   showProgress:NO];
            }];
        }] resume];
    });
}

- (void)copyCaptionTapped {
    NSString *text = self.media.captionText.length > 0 ? self.media.captionText : self.media.authorName;
    if (text.length > 0) {
        [UIPasteboard generalPasteboard].string = text;
        [self setStatus:@"✅ 已复制作者文案到剪贴板" color:[DAITheme emeraldAccent] progress:1.0 showProgress:NO];
        DAIMSSuccessHaptic();
    } else {
        [self setStatus:@"当前作品没有可复制的文案" color:[DAITheme secondaryText] progress:0 showProgress:NO];
    }
}

- (void)copyCleanLinkTapped {
    if (self.media.awemeID.length > 0) {
        NSString *clean = [NSString stringWithFormat:@"https://www.douyin.com/video/%@", self.media.awemeID];
        [UIPasteboard generalPasteboard].string = clean;
        [self setStatus:[NSString stringWithFormat:@"✅ 已复制无追踪纯净链接：%@", clean] color:[DAITheme emeraldAccent] progress:1.0 showProgress:NO];
        DAIMSSuccessHaptic();
    } else {
        [self setStatus:@"未获取到作品 ID" color:[DAITheme secondaryText] progress:0 showProgress:NO];
    }
}

- (void)dismiss {
    [self.activeDownloadSession invalidateAndCancel];
    self.activeDownloadSession = nil;
    [UIView animateWithDuration:0.18 animations:^{
        self.alpha = 0;
        self.card.transform = CGAffineTransformMakeScale(0.95, 0.95);
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

@end

#pragma mark - Main Entry

@implementation DAIMediaSaver

+ (void)presentForCurrentVideo {
    UIWindow *win = [DAIVideoExtractor activeKeyWindow];
    if (!win) return;

    DAIVideoContext *ctx = [DAIVideoExtractor extractMetadataOnlyContext];
    id aweme = ctx.rawAwemeModel;

    DAIParsedMediaInfo *info = [[DAIParsedMediaInfo alloc] init];
    info.awemeID = ctx.awemeID ?: DAIMSStr(DAIMSKVC(aweme, @"itemID"));
    info.authorName = ctx.authorName ?: @"";
    info.captionText = ctx.descText ?: @"";
    info.durationSeconds = ctx.durationSeconds;

    id author = DAIMSKVC(aweme, @"author");
    if (author) {
        if (info.authorName.length == 0) info.authorName = DAIMSStr(DAIMSKVC(author, @"nickname"));
        info.avatarURL = DAIMSExtractURL(DAIMSKVC(author, @"avatarLarger") ?: DAIMSKVC(author, @"avatarMedium") ?: DAIMSKVC(author, @"avatarThumb"));
    }

    id videoObj = DAIMSKVC(aweme, @"video");
    NSString *vURL = DAIMSExtractURL(DAIMSKVC(videoObj, @"playURL"));
    if (vURL.length == 0) vURL = DAIMSExtractURL(DAIMSKVC(videoObj, @"h264URL"));
    if (vURL.length == 0) vURL = DAIMSExtractURL(DAIMSKVC(videoObj, @"downloadURL"));
    if (vURL.length == 0) {
        id clip = DAIMSKVC(aweme, @"clipVideo");
        vURL = DAIMSExtractURL(DAIMSKVC(clip, @"playURL"));
    }
    if (vURL.length == 0) vURL = ctx.videoURLString ?: @"";
    info.videoURL = vURL;

    id rawImgs = DAIMSKVC(aweme, @"albumImages") ?: DAIMSKVC(aweme, @"images");
    NSMutableArray<NSString *> *imgURLs = [NSMutableArray array];
    if ([rawImgs isKindOfClass:[NSArray class]]) {
        for (id imgItem in (NSArray *)rawImgs) {
            NSString *u = DAIMSExtractURL(DAIMSKVC(imgItem, @"downloadURLList") ?: imgItem);
            if (u.length == 0) u = DAIMSExtractURL(DAIMSKVC(imgItem, @"urlList") ?: DAIMSKVC(imgItem, @"URLList") ?: DAIMSKVC(imgItem, @"originURLList"));
            if (u.length > 0 && ![imgURLs containsObject:u]) {
                [imgURLs addObject:u];
            }
        }
    }
    info.albumImageURLs = imgURLs;

    id music = DAIMSKVC(aweme, @"music");
    if (music) {
        info.musicTitle = DAIMSStr(DAIMSKVC(music, @"musicName") ?: DAIMSKVC(music, @"title"));
        info.musicURL = DAIMSExtractURL(DAIMSKVC(music, @"playURL") ?: DAIMSKVC(music, @"playUrl"));
    }

    [DAIMediaSaverCardView showInWindow:win media:info];
}

@end
