#import "DAIFloatingButton.h"
#import "DAIConfig.h"
#import "DAIVideoExtractor.h"
#import "DAIApiClient.h"
#import "DAIFloatingCard.h"
#import "DAISettingsController.h"
#import "DAIMusicRecognizer.h"
#import "DAIJokerProfile.h"
#import "DAIMediaSaver.h"
#import "DAIWorkInspector.h"

static NSString * const kDAIBtnCenterXKey = @"dai_btn_center_x";
static NSString * const kDAIBtnCenterYKey = @"dai_btn_center_y";

@interface DAIFloatingButton ()
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) CAGradientLayer *ringGradientLayer;
@property (nonatomic, strong) CAShapeLayer *ringMaskLayer;
@property (nonatomic, strong) CAGradientLayer *innerGlowLayer;
@property (nonatomic, strong) CAShapeLayer *sparkleLayer;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong, nullable) NSTimer *idleTimer;
@property (nonatomic, assign) BOOL isDockedIdle;
@end

@implementation DAIFloatingButton

static DAIFloatingButton *gFloatingButton = nil;

+ (CGFloat)diameterForStyle:(DAIButtonSizeStyle)style {
    switch (style) {
        case DAIButtonSizeSmall:  return 42.0;
        case DAIButtonSizeLarge:  return 54.0;
        case DAIButtonSizeMedium:
        default:                  return 48.0;
    }
}

+ (void)syncVisibilityWithConfig {
    dispatch_async(dispatch_get_main_queue(), ^{
        DAIConfig *cfg = [DAIConfig shared];
        if (!cfg.pluginEnabled) {
            if (gFloatingButton) {
                [gFloatingButton cancelIdleTimer];
                [gFloatingButton removeFromSuperview];
            }
            return;
        }

        UIWindow *window = [DAIVideoExtractor activeKeyWindow];
        if (!window) return;

        CGFloat d = [self diameterForStyle:cfg.buttonSizeStyle];
        if (!gFloatingButton) {
            gFloatingButton = [[DAIFloatingButton alloc] initWithFrame:CGRectMake(0, 0, d, d)];
        }
        if (gFloatingButton.superview != window) {
            [window addSubview:gFloatingButton];
            [gFloatingButton restoreSavedPositionInWindow:window];
        }
        [window bringSubviewToFront:gFloatingButton];
        [gFloatingButton applyStyleLive];
        [gFloatingButton scheduleIdleDock];
    });
}

+ (void)applyAppearanceFromConfig {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gFloatingButton) {
            [self syncVisibilityWithConfig];
            return;
        }
        if (![DAIConfig shared].pluginEnabled) {
            [self syncVisibilityWithConfig];
            return;
        }
        [gFloatingButton applyStyleLive];
    });
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.clipsToBounds = NO;
        self.layer.shadowColor = [UIColor colorWithRed:0.15 green:0.42 blue:0.95 alpha:1.0].CGColor;
        self.layer.shadowOpacity = 0.42;
        self.layer.shadowOffset = CGSizeMake(0, 4);
        self.layer.shadowRadius = 10.0;

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
        self.blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
        self.blurView.userInteractionEnabled = NO;
        self.blurView.clipsToBounds = YES;
        [self addSubview:self.blurView];

        // Subtle inner radial-like diagonal tint
        self.innerGlowLayer = [CAGradientLayer layer];
        self.innerGlowLayer.colors = @[
            (id)[UIColor colorWithRed:0.14 green:0.20 blue:0.38 alpha:0.78].CGColor,
            (id)[UIColor colorWithRed:0.08 green:0.12 blue:0.22 alpha:0.90].CGColor
        ];
        self.innerGlowLayer.startPoint = CGPointMake(0, 0);
        self.innerGlowLayer.endPoint = CGPointMake(1, 1);
        [self.blurView.contentView.layer addSublayer:self.innerGlowLayer];

        // Luminous gradient border ring
        self.ringGradientLayer = [CAGradientLayer layer];
        self.ringGradientLayer.colors = @[
            (id)[UIColor colorWithRed:0.34 green:0.86 blue:0.98 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.42 green:0.52 blue:1.00 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.30 green:0.82 blue:0.68 alpha:1.0].CGColor
        ];
        self.ringGradientLayer.startPoint = CGPointMake(0, 0);
        self.ringGradientLayer.endPoint = CGPointMake(1, 1);
        self.ringMaskLayer = [CAShapeLayer layer];
        self.ringMaskLayer.fillColor = [UIColor clearColor].CGColor;
        self.ringMaskLayer.strokeColor = [UIColor whiteColor].CGColor;
        self.ringMaskLayer.lineWidth = 2.0;
        self.ringGradientLayer.mask = self.ringMaskLayer;
        [self.layer addSublayer:self.ringGradientLayer];

        // Drawn 4-point AI sparkle star (top-right inside badge)
        self.sparkleLayer = [CAShapeLayer layer];
        self.sparkleLayer.fillColor = [UIColor colorWithRed:0.52 green:0.92 blue:1.0 alpha:1.0].CGColor;
        [self.layer addSublayer:self.sparkleLayer];

        // Crisp "AI" label
        self.badgeLabel = [[UILabel alloc] init];
        self.badgeLabel.text = @"AI";
        self.badgeLabel.textColor = [UIColor whiteColor];
        self.badgeLabel.textAlignment = NSTextAlignmentCenter;
        self.badgeLabel.userInteractionEnabled = NO;
        [self addSubview:self.badgeLabel];

        [self addTarget:self action:@selector(touchDownAnim) forControlEvents:UIControlEventTouchDown];
        [self addTarget:self action:@selector(touchUpAnim) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        lp.minimumPressDuration = 0.45;
        [self addGestureRecognizer:lp];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat radius = MIN(w, h) * 0.5;

    self.blurView.frame = self.bounds;
    self.blurView.layer.cornerRadius = radius;
    self.innerGlowLayer.frame = self.blurView.bounds;

    self.ringGradientLayer.frame = self.bounds;
    UIBezierPath *ringPath = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, 1.0, 1.0) cornerRadius:radius - 1.0];
    self.ringMaskLayer.path = ringPath.CGPath;

    // Label slightly offset left-bottom to balance top-right sparkle
    self.badgeLabel.font = [UIFont systemFontOfSize:round(w * 0.31) weight:UIFontWeightBold];
    self.badgeLabel.frame = CGRectMake(0, h * 0.10, w * 0.90, h * 0.84);

    // 4-point star path
    CGFloat sx = w * 0.72;
    CGFloat sy = h * 0.27;
    CGFloat sr = w * 0.135;
    CGFloat ir = sr * 0.30;
    UIBezierPath *star = [UIBezierPath bezierPath];
    [star moveToPoint:CGPointMake(sx, sy - sr)];
    [star addQuadCurveToPoint:CGPointMake(sx + sr, sy) controlPoint:CGPointMake(sx + ir, sy - ir)];
    [star addQuadCurveToPoint:CGPointMake(sx, sy + sr) controlPoint:CGPointMake(sx + ir, sy + ir)];
    [star addQuadCurveToPoint:CGPointMake(sx - sr, sy) controlPoint:CGPointMake(sx - ir, sy + ir)];
    [star addQuadCurveToPoint:CGPointMake(sx, sy - sr) controlPoint:CGPointMake(sx - ir, sy - ir)];
    [star closePath];
    self.sparkleLayer.path = star.CGPath;
}

- (void)applyStyleLive {
    DAIConfig *cfg = [DAIConfig shared];
    CGFloat d = [DAIFloatingButton diameterForStyle:cfg.buttonSizeStyle];
    CGPoint oldCenter = self.center;
    self.bounds = CGRectMake(0, 0, d, d);
    if (self.window) {
        self.center = [self clampedCenter:oldCenter inWindow:self.window];
    }
    [self setNeedsLayout];
    if (!cfg.buttonAutoDockFade) {
        [self wakeUpAnimated:YES];
    } else {
        [self scheduleIdleDock];
    }
}

- (void)touchDownAnim {
    [self wakeUpAnimated:YES];
    [UIView animateWithDuration:0.12 animations:^{
        self.transform = CGAffineTransformMakeScale(0.90, 0.90);
    }];
}

- (void)touchUpAnim {
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.65 initialSpringVelocity:0.8 options:0 animations:^{
        self.transform = CGAffineTransformIdentity;
    } completion:nil];
    [self scheduleIdleDock];
}

- (void)cancelIdleTimer {
    [self.idleTimer invalidate];
    self.idleTimer = nil;
}

- (void)scheduleIdleDock {
    [self cancelIdleTimer];
    if (![DAIConfig shared].buttonAutoDockFade) return;
    __weak typeof(self) weakSelf = self;
    self.idleTimer = [NSTimer scheduledTimerWithTimeInterval:3.5 repeats:NO block:^(NSTimer * _Nonnull timer) {
        [weakSelf enterIdleDock];
    }];
}

- (void)enterIdleDock {
    if (!self.window || ![DAIConfig shared].buttonAutoDockFade) return;
    self.isDockedIdle = YES;
    CGFloat w = self.window.bounds.size.width;
    BOOL onLeft = (self.center.x < w * 0.5);
    CGFloat tuckedX = onLeft ? (self.bounds.size.width * 0.24) : (w - self.bounds.size.width * 0.24);
    [UIView animateWithDuration:0.35 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.alpha = 0.48;
        self.center = CGPointMake(tuckedX, self.center.y);
    } completion:nil];
}

- (void)wakeUpAnimated:(BOOL)animated {
    [self cancelIdleTimer];
    if (!self.window) return;
    BOOL wasDocked = self.isDockedIdle;
    self.isDockedIdle = NO;
    CGFloat w = self.window.bounds.size.width;
    CGFloat half = self.bounds.size.width * 0.5;
    BOOL onLeft = (self.center.x < w * 0.5);
    CGFloat activeX = onLeft ? (half + 8.0) : (w - half - 8.0);
    void (^updates)(void) = ^{
        self.alpha = 1.0;
        if (wasDocked) {
            self.center = CGPointMake(activeX, self.center.y);
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.6 options:0 animations:updates completion:nil];
    } else {
        updates();
    }
}

- (void)restoreSavedPositionInWindow:(UIWindow *)window {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat x = [ud doubleForKey:kDAIBtnCenterXKey];
    CGFloat y = [ud doubleForKey:kDAIBtnCenterYKey];
    if (x <= 0 || y <= 0) {
        x = window.bounds.size.width - self.bounds.size.width * 0.5 - 8.0;
        y = window.bounds.size.height * 0.36;
    }
    self.center = [self clampedCenter:CGPointMake(x, y) inWindow:window];
}

- (CGPoint)clampedCenter:(CGPoint)pt inWindow:(UIWindow *)window {
    CGFloat half = self.bounds.size.width * 0.5;
    CGFloat minX = half + 6.0;
    CGFloat maxX = window.bounds.size.width - half - 6.0;
    CGFloat minY = 92.0;
    CGFloat maxY = window.bounds.size.height - 110.0;
    return CGPointMake(MAX(minX, MIN(maxX, pt.x)), MAX(minY, MIN(maxY, pt.y)));
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIWindow *window = self.window;
    if (!window) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        [self wakeUpAnimated:NO];
    }
    CGPoint delta = [pan translationInView:window];
    self.center = [self clampedCenter:CGPointMake(self.center.x + delta.x, self.center.y + delta.y) inWindow:window];
    [pan setTranslation:CGPointZero inView:window];

    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat half = self.bounds.size.width * 0.5;
        CGFloat snapX = (self.center.x < window.bounds.size.width * 0.5) ? (half + 8.0) : (window.bounds.size.width - half - 8.0);
        CGPoint finalPt = [self clampedCenter:CGPointMake(snapX, self.center.y) inWindow:window];
        [UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0.6 options:0 animations:^{
            self.center = finalPt;
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
        [[NSUserDefaults standardUserDefaults] setDouble:finalPt.x forKey:kDAIBtnCenterXKey];
        [[NSUserDefaults standardUserDefaults] setDouble:finalPt.y forKey:kDAIBtnCenterYKey];
        [self scheduleIdleDock];
    }
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)lp {
    if (lp.state == UIGestureRecognizerStateBegan) {
        [self wakeUpAnimated:YES];
        self.transform = CGAffineTransformIdentity;
        [DAISettingsController presentFromTopViewController];
    }
}

- (void)handleTap {
    BOOL wasDocked = self.isDockedIdle;
    [self touchUpAnim];
    if (wasDocked) {
        // First tap wakes up from edge dock cleanly
        return;
    }
    if ([DAIConfig shared].confirmBeforeAnalyze) {
        [self promptConfirmVideoAnalysis];
    } else {
        [self triggerVideoAnalysis];
    }
}

- (NSString *)currentModeAndModelSummary {
    DAIConfig *cfg = [DAIConfig shared];
    if (cfg.runMode == DAIRunModeSingle) {
        return [NSString stringWithFormat:@"%@ · %@", [DAIConfig shortNameForProvider:cfg.singleProvider], [cfg modelForProvider:cfg.singleProvider]];
    }
    if (cfg.runMode == DAIRunModeRelay) {
        return [NSString stringWithFormat:@"接力：%@ → %@",
                [DAIConfig shortNameForProvider:cfg.relayExtractorProvider],
                [DAIConfig shortNameForProvider:cfg.relayWriterProvider]];
    }
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    if (cfg.parallelEnableGemini)   [list addObject:@"Gemini"];
    if (cfg.parallelEnableGPT)      [list addObject:@"GPT"];
    if (cfg.parallelEnableDeepSeek) [list addObject:@"DeepSeek"];
    if (list.count == 0) [list addObject:@"Gemini"];
    return [NSString stringWithFormat:@"并行对比：%@", [list componentsJoinedByString:@" + "]];
}

- (void)promptConfirmVideoAnalysis {
    UIViewController *top = [DAIVideoExtractor topMostViewController];
    if (!top) {
        [self triggerVideoAnalysis];
        return;
    }
    DAIVideoContext *previewCtx = [DAIVideoExtractor extractCurrentVideoContextExcludingViews:@[self]];
    NSString *videoSnippet = previewCtx.descText.length > 0 ? previewCtx.descText : @"（当前播放画面）";
    if (videoSnippet.length > 28) {
        videoSnippet = [[videoSnippet substringToIndex:28] stringByAppendingString:@"…"];
    }
    NSString *msg = [NSString stringWithFormat:@"模型：%@\n模板：%@\n视频：%@",
                     [self currentModeAndModelSummary],
                     [[DAIConfig shared] activeTemplateTitle],
                     videoSnippet];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"确认分析当前视频？" message:msg preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"开始 AI 分析" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf triggerVideoAnalysisWithPreExtractedContext:previewCtx];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"📊 作品详细数据（播放/点赞/属地/主页）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [DAIWorkInspector presentForCurrentVideo];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"📥 无水印解析与保存（视频/图集/原声）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [DAIMediaSaver presentForCurrentVideo];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"🎵 一键识曲（原声识别）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [DAIMusicRecognizer recognizeCurrentVideoMusic];
    }]];
    if ([DAIConfig shared].jokerEnabled) {
        [alert addAction:[UIAlertAction actionWithTitle:@"🤡 变身小丑（模拟此作者主页）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [DAIJokerProfile triggerFromCurrentScreenAuthor];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

- (void)triggerVideoAnalysis {
    DAIVideoContext *ctx = [DAIVideoExtractor extractCurrentVideoContextExcludingViews:@[self]];
    [self triggerVideoAnalysisWithPreExtractedContext:ctx];
}

- (void)triggerVideoAnalysisWithPreExtractedContext:(DAIVideoContext *)ctx {
    UIWindow *window = [DAIVideoExtractor activeKeyWindow];
    if (!window) return;

    DAIFloatingCard *card = [DAIFloatingCard showInWindow:window];
    card.currentVideoContext = ctx;
    [card showLoadingWithStatus:@"正在提取当前视频信息…"];

    __weak typeof(self) weakSelf = self;
    __weak typeof(card) weakCard = card;
    card.onRetryTapped = ^{
        [weakSelf triggerVideoAnalysis];
    };
    card.onSettingsTapped = ^{
        [DAISettingsController presentFromTopViewController];
    };
    card.onHistoryTapped = ^{
        [DAISettingsController presentHistoryFromTopViewController];
    };

    [DAIApiClient analyzeVideoContext:ctx onStatus:^(NSString *statusMessage) {
        [weakCard showLoadingWithStatus:statusMessage];
    } completion:^(DAIAnalysisResult *result) {
        [weakCard showResult:result];
    }];
}

@end
