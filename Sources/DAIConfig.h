#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

#ifndef DAI_VERSION
#define DAI_VERSION "1.0.4"
#endif

#ifndef DAI_BUILD_TIME
#define DAI_BUILD_TIME "2026-12-06"
#endif

static NSString * const kDAIRepoURLString = @"https://github.com/hujj33-stack/DouyinAIHelper";

typedef NS_ENUM(NSInteger, DAIProvider) {
    DAIProviderGemini = 0,
    DAIProviderGPT = 1,
    DAIProviderDeepSeek = 2
};

typedef NS_ENUM(NSInteger, DAIRunMode) {
    DAIRunModeSingle = 0,       // 单模型直出
    DAIRunModeParallel = 1,     // 多模型并行对比
    DAIRunModeRelay = 2         // 双模型接力学习（看视频/画面 -> 深度整理）
};

typedef NS_ENUM(NSInteger, DAIButtonSizeStyle) {
    DAIButtonSizeSmall = 0,     // 42pt
    DAIButtonSizeMedium = 1,    // 48pt
    DAIButtonSizeLarge = 2      // 54pt
};

@interface DAIModelOption : NSObject
@property (nonatomic, copy) NSString *modelId;
@property (nonatomic, copy) NSString *tierLabel;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, assign) BOOL supportsVision;
@property (nonatomic, assign) BOOL supportsVideo;
+ (instancetype)optionWithId:(NSString *)modelId tier:(NSString *)tier subtitle:(NSString *)subtitle vision:(BOOL)vision video:(BOOL)video;
@end

@interface DAIURLPreset : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *urlString;
@property (nonatomic, assign) BOOL isOpenAICompat;
+ (instancetype)presetWithTitle:(NSString *)title url:(NSString *)url openAICompat:(BOOL)compat;
@end

@interface DAIPromptTemplate : NSObject
@property (nonatomic, copy) NSString *templateId;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *promptText;
+ (instancetype)templateWithId:(NSString *)tid title:(NSString *)title prompt:(NSString *)prompt;
@end

@interface DAIHistoryItem : NSObject
@property (nonatomic, copy) NSString *itemId;
@property (nonatomic, copy) NSString *createdAt;
@property (nonatomic, copy) NSString *videoTitle;
@property (nonatomic, copy) NSString *authorName;
@property (nonatomic, copy) NSString *providerSummary;
@property (nonatomic, copy) NSString *contentText;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
@end

@interface DAIConfig : NSObject

+ (instancetype)shared;

// Plugin metadata
+ (NSString *)pluginDisplayName;
+ (NSString *)pluginVersion;
+ (NSString *)buildTimeString;
+ (NSString *)repoURLString;

// Master enable switch (default NO - must be enabled in Douyin Settings)
@property (nonatomic, assign) BOOL pluginEnabled;
@property (nonatomic, assign) BOOL hasAcceptedNotice;

// v3.1 Cleaner, Music Recognition & Joker Profile Simulation
@property (nonatomic, assign) BOOL cleanerExcludeMutualAndClose;
@property (nonatomic, assign) NSInteger cleanerInactiveDays; // 90 / 180 / 365
@property (nonatomic, copy) NSString *musicAuddToken;
@property (nonatomic, assign) BOOL jokerEnabled;
@property (nonatomic, assign) BOOL jokerAutoRestoreOnRestart;
@property (nonatomic, assign) BOOL jokerPullRefreshRestore;
@property (nonatomic, assign) BOOL hasAcceptedJokerDisclaimer;

// v1.0.2 Custom external work parser endpoint & optional API Key
@property (nonatomic, copy) NSString *workParserEndpoint;
@property (nonatomic, copy) NSString *workParserApiKey;

// v1.0.3 Live Room Local Gift Simulation (100% local rendering, zero real diamond deduction)
@property (nonatomic, assign) BOOL liveLocalGiftEnabled;
@property (nonatomic, assign) long long liveLocalDiamondConfigured;
@property (nonatomic, assign) long long liveLocalDiamondCurrent;
@property (nonatomic, assign) BOOL liveLocalWealthLevelEnabled;
@property (nonatomic, assign) NSInteger liveLocalWealthLevel; // 1 ~ 75
@property (nonatomic, assign) BOOL liveLocalSyncRankEnabled;
@property (nonatomic, assign) BOOL liveLocalEnterBannerEnabled;
@property (nonatomic, assign) BOOL hasAcceptedLiveGiftDisclaimer;

// v1.0.4 Anti-Misclick Confirmations (Follow / Like / Collect) & Live Real-Time Viewer Count
@property (nonatomic, assign) BOOL confirmFollowEnabled;
@property (nonatomic, assign) BOOL confirmLikeEnabled;
@property (nonatomic, assign) BOOL confirmCollectEnabled;
@property (nonatomic, assign) BOOL liveRealtimeViewerCountEnabled;

// v1.0.4 Auto Spark (自动续火花)
@property (nonatomic, assign) BOOL autoSparkEnabled;
@property (nonatomic, copy) NSString *autoSparkMessageText;
@property (nonatomic, assign) BOOL autoSparkTimeWindowEnabled;
@property (nonatomic, assign) NSInteger autoSparkStartMinute; // 0..1439 (default 08:00 = 480)
@property (nonatomic, assign) NSInteger autoSparkEndMinute;   // 0..1439 (default 23:00 = 1380)
@property (nonatomic, assign) BOOL autoSparkShowToast;
@property (nonatomic, assign) BOOL autoSparkShowAllDoneToast;

// v1.0.4 Voice Forward & Custom Voice Duration (语音转发与自定义时长 · 对方可见)
@property (nonatomic, assign) BOOL voiceForwardEnabled;
@property (nonatomic, assign) BOOL voiceCustomDurationEnabled;
@property (nonatomic, assign) NSInteger voiceCustomDurationSeconds; // 1 ~ 999 秒 (default 60)

// v1.0.4 Feed Video Exact Publish Time & IP/Location Label (播放页文案下方发布时间+属地)
@property (nonatomic, assign) BOOL videoMetaLabelEnabled;
@property (nonatomic, assign) CGFloat videoMetaFontSize;      // 10.0 ~ 16.0 pt (default 12.0)
@property (nonatomic, assign) CGFloat videoMetaVerticalOffset; // -24.0 ~ +40.0 pt (default 0.0)

// v4.4 Verified Playback & Feed Enhancements (40.6.0 exact selectors)
@property (nonatomic, assign) BOOL playbackAutoPlayNext;
@property (nonatomic, assign) double playbackDefaultRate; // 1.0 / 1.25 / 1.5 / 2.0
@property (nonatomic, assign) BOOL playbackHomeFullscreen;
@property (nonatomic, assign) BOOL playbackPinchGuard;
@property (nonatomic, assign) BOOL playbackFilterAds;
@property (nonatomic, assign) BOOL playbackFilterLive;
@property (nonatomic, assign) NSInteger playbackLowLikesMin; // 0 = off, 500 / 1000 / 5000 / 10000
- (NSInteger)activePlaybackFeatureCount;

// v4.5 Verified Private Message Anti-Recall Guard (zero normal-IM corruption)
@property (nonatomic, assign) BOOL recallGuardEnabled;
@property (nonatomic, assign) BOOL recallShowToast;

// Run mode & provider routing
@property (nonatomic, assign) DAIRunMode runMode;
@property (nonatomic, assign) DAIProvider singleProvider;
@property (nonatomic, assign) BOOL parallelEnableGemini;
@property (nonatomic, assign) BOOL parallelEnableGPT;
@property (nonatomic, assign) BOOL parallelEnableDeepSeek;
@property (nonatomic, assign) DAIProvider relayExtractorProvider;
@property (nonatomic, assign) DAIProvider relayWriterProvider;

// Gemini config
@property (nonatomic, copy) NSString *geminiBaseURL;
@property (nonatomic, copy) NSString *geminiApiKey;
@property (nonatomic, copy) NSString *geminiModel;
@property (nonatomic, assign) BOOL geminiUseOpenAICompat;
@property (nonatomic, assign) BOOL sendVideoToGemini;
@property (nonatomic, assign) NSInteger maxVideoMB;

// GPT config
@property (nonatomic, copy) NSString *gptBaseURL;
@property (nonatomic, copy) NSString *gptApiKey;
@property (nonatomic, copy) NSString *gptModel;
@property (nonatomic, assign) BOOL sendScreenshotToGPT;

// DeepSeek config
@property (nonatomic, copy) NSString *deepseekBaseURL;
@property (nonatomic, copy) NSString *deepseekApiKey;
@property (nonatomic, copy) NSString *deepseekModel;
@property (nonatomic, assign) BOOL deepseekSendScreenshot;
@property (nonatomic, assign) BOOL deepseekThinkingEnabled;

// Prompt & Templates
@property (nonatomic, copy) NSString *selectedTemplateId;
@property (nonatomic, copy) NSString *customPrompt;

// Floating Button & Card UI preferences
@property (nonatomic, assign) DAIButtonSizeStyle buttonSizeStyle;
@property (nonatomic, assign) BOOL buttonAutoDockFade;
@property (nonatomic, assign) BOOL confirmBeforeAnalyze;
@property (nonatomic, assign) CGFloat savedCardWidth;
@property (nonatomic, assign) CGFloat savedCardHeight;

// Helpers
+ (NSString *)displayNameForProvider:(DAIProvider)provider;
+ (NSString *)shortNameForProvider:(DAIProvider)provider;
+ (NSString *)displayNameForMode:(DAIRunMode)mode;
+ (NSArray<DAIModelOption *> *)presetModelsForProvider:(DAIProvider)provider;
+ (NSArray<DAIURLPreset *> *)urlPresetsForProvider:(DAIProvider)provider;
+ (NSArray<DAIPromptTemplate *> *)promptTemplates;
+ (NSString *)defaultPrompt;

- (NSString *)baseURLForProvider:(DAIProvider)provider;
- (void)setBaseURL:(NSString *)url forProvider:(DAIProvider)provider;
- (NSString *)apiKeyForProvider:(DAIProvider)provider;
- (void)setApiKey:(NSString *)key forProvider:(DAIProvider)provider;
- (NSString *)modelForProvider:(DAIProvider)provider;
- (void)setModel:(NSString *)model forProvider:(DAIProvider)provider;

- (NSArray<NSString *> *)cachedFetchedModelsForProvider:(DAIProvider)provider;
- (void)setCachedFetchedModels:(NSArray<NSString *> *)models forProvider:(DAIProvider)provider;

- (NSString *)activePromptText;
- (NSString *)activeTemplateTitle;
- (void)resetPromptToDefault;
- (void)resetPreferencesKeepingKeys:(BOOL)keepKeys;

// URL normalization & modality checks
+ (NSString *)normalizedOpenAIChatURL:(NSString *)rawURL defaultBase:(NSString *)defaultBase;
+ (NSString *)normalizedOpenAIModelsURL:(NSString *)rawURL defaultBase:(NSString *)defaultBase;
+ (NSString *)normalizedGeminiRootURL:(NSString *)rawURL;
+ (BOOL)deepSeekModelSupportsVision:(NSString *)modelId;

// History storage (recent 30)
- (NSArray<DAIHistoryItem *> *)historyItems;
- (void)addHistoryItem:(DAIHistoryItem *)item;
- (void)deleteHistoryItemAtIndex:(NSUInteger)index;
- (void)clearAllHistory;

@end

NS_ASSUME_NONNULL_END
