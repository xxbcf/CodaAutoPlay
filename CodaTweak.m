//  CodaLyric —— 精简版（只做一件事：把歌词放到锁屏）
//  ─────────────────────────────────────────────────────────────
//  这个文件是“砍到只剩歌词”的版本：
//
//    · 只有一个开关：Coda 设置页左上角「锁屏歌词」→「锁屏歌词」，
//      一个开关 + 一行状态（当前几句、来源、第几句）。
//    · 没有任何底栏、手势、播放控制、诊断日志、设置子页面。
//    · 歌词来源两个：lrclib.net（Coda 自己用的）→ 查不到再换网易云。
//    · 匹配规则照抄 Coda 源码（LyricsMatching.swift）：
//      歌名去注释/认版本标签，歌手拆开比，时长容差 min(12,max(3,4%))。
//    · 显示方式：把当前这句写进「正在播放」的副标题（artist 字段），
//      并且钩住 setNowPlayingInfo: 防止 App 把它改回去（这就是以前
//      “歌词和歌手名来回跳”的根因）。
//
//  编译：GitHub Actions，见 .github/workflows/build.yml
//  用法：注入干净官方 IPA，Frameworks/ 里（文件名以编译产物为准），自己的证书签名。
//  ─────────────────────────────────────────────────────────────
//  v2.0-lite (2026-12-11) 由 v1.35 精简而来。
//  v4.1 (2026-12-12) 显示还是 v3.1 的老样子（歌词写第二行，已实测不跳）。
//  这一版只解决“搜不到歌词”：lrclib → 网易云（带歌手）→ 网易云（只歌名）
//  → QQ 音乐，四档一路兜底。QQ 那条是照 Coda 自己的第六个源补的，
//  中文歌和冷门歌覆盖比 lrclib 好。
//  v3.1 (2026-12-11) 修编译错误：全角括号 ''（'' ''【'' 这类字符写进 char 字面量
//  在 iOS SDK 下报 "character too large"，改用码点 0xFF08 / 0x3010 / 0xFF09 / 0x3011。
//  v3.0 (2026-12-11) 入口改回“设置页 → 锁屏歌词”，去掉双指长按。
//  v2.2 (2026-12-11) 去掉 AudioToolbox 依赖（改用 UIKit 的震动反馈），
//  这样仓库里旧的 build.yml（没有 -framework AudioToolbox）也能编过。
//  v2.1 (2026-12-11) 修“歌词和歌手名来回跳”：setter 钩子改成**先改后写**，
//  全程只写一次，App 自己的“歌手 · 专辑”没有上屏的机会。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

#pragma mark - 常量

static NSString * const kCodaExecutableName = @"CodaIOS";
static NSString * const kLyricEnabledKey = @"CodaLyricEnabled";
static NSString * const kSourceOrderKey = @"CodaLyricSourceOrder";
static NSString * const kSourceEnabledKey = @"CodaLyricSourceEnabledMap";
static NSString * const kTimeOffsetKey = @"CodaLyricTimeOffset";
static NSString * const kLyricLineModeKey = @"CodaLyricLineMode";   // "title"=歌名行（默认）/ "artist"=副标题行
static const char * const kVersionString = "v6.1";

#pragma mark - 数据模型

@interface CodaLyricLine : NSObject
@property (nonatomic, assign) double time;
@property (nonatomic, copy) NSString *text;
@end

@implementation CodaLyricLine
@end

#pragma mark - 文本工具

/// 繁体 → 简体。锁屏那行字又小又窄，统一成简体更好认。
static NSString *CodaSimplified(NSString *text) {
    if (text.length == 0) return text;
    NSMutableString *mutable = [text mutableCopy];
    Boolean ok = CFStringTransform((__bridge CFMutableStringRef)mutable, NULL,
                                   CFSTR("Traditional-Simplified"), false);
    if (ok && mutable.length > 0) return [mutable copy];
    return text;
}

/// 解析 LRC：[mm:ss.xx] / [mm:ss:xx] 都认，一行多个时间戳也认，
/// [offset:±ms] 也算进去。少于 3 句就当失败。
static NSArray<CodaLyricLine *> *CodaParseLRC(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length < 8) return nil;
    NSString *text = raw;
    if ([text containsString:@"\\n"]) {
        text = [text stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
        text = [text stringByReplacingOccurrencesOfString:@"\\r" withString:@""];
    }
    NSRegularExpression *tagRE =
        [NSRegularExpression regularExpressionWithPattern:@"\\[(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?\\]"
                                                  options:0 error:NULL];
    NSRegularExpression *offsetRE =
        [NSRegularExpression regularExpressionWithPattern:@"\\[offset:\\s*([+-]?\\d+)\\]"
                                                  options:NSRegularExpressionCaseInsensitive error:NULL];
    if (!tagRE) return nil;
    NSMutableArray<CodaLyricLine *> *lines = [NSMutableArray array];
    double offset = 0.0;
    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet newlineCharacterSet]]) {
        if (rawLine.length == 0) continue;
        NSTextCheckingResult *om = [offsetRE firstMatchInString:rawLine options:0
                                                          range:NSMakeRange(0, rawLine.length)];
        if (om) {
            offset = [[rawLine substringWithRange:[om rangeAtIndex:1]] doubleValue] / 1000.0;
            continue;
        }
        NSArray<NSTextCheckingResult *> *matches =
            [tagRE matchesInString:rawLine options:0 range:NSMakeRange(0, rawLine.length)];
        if (matches.count == 0) continue;
        NSTextCheckingResult *last = [matches lastObject];
        NSUInteger start = last.range.location + last.range.length;
        if (start > rawLine.length) continue;
        NSString *lineText = [[rawLine substringFromIndex:start]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (lineText.length == 0) continue;
        for (NSTextCheckingResult *m in matches) {
            double minutes = [[rawLine substringWithRange:[m rangeAtIndex:1]] doubleValue];
            double seconds = [[rawLine substringWithRange:[m rangeAtIndex:2]] doubleValue];
            double fraction = 0.0;
            if (m.numberOfRanges > 3 && [m rangeAtIndex:3].location != NSNotFound) {
                NSString *frac = [rawLine substringWithRange:[m rangeAtIndex:3]];
                double scale = 1.0;
                for (NSUInteger k = 0; k < frac.length; k++) scale *= 10.0;
                if (frac.length > 0) fraction = [frac doubleValue] / scale;
            }
            CodaLyricLine *line = [[CodaLyricLine alloc] init];
            line.time = minutes * 60.0 + seconds + fraction + offset;
            line.text = CodaSimplified(lineText);
            [lines addObject:line];
        }
    }
    if (lines.count < 3) return nil;
    [lines sortUsingComparator:^NSComparisonResult(id a, id b) {
        double ta = ((CodaLyricLine *)a).time, tb = ((CodaLyricLine *)b).time;
        if (ta < tb) return NSOrderedAscending;
        if (ta > tb) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return lines;
}

/// 只有纯文本歌词时：按行均分到整首歌。时间不准，但胜在没有强。
static NSArray<CodaLyricLine *> *CodaLinesFromPlainText(NSString *text, double duration) {
    if (![text isKindOfClass:[NSString class]] || text.length < 10) return nil;
    if (duration < 10.0) return nil;
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:
                              [NSCharacterSet newlineCharacterSet]]) {
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0) [texts addObject:trimmed];
    }
    if (texts.count < 3) return nil;
    double step = duration * 0.98 / (double)texts.count;
    NSMutableArray<CodaLyricLine *> *lines = [NSMutableArray array];
    for (NSUInteger i = 0; i < texts.count; i++) {
        CodaLyricLine *line = [[CodaLyricLine alloc] init];
        line.time = step * (double)i;
        line.text = CodaSimplified(texts[i]);
        [lines addObject:line];
    }
    return lines;
}

#pragma mark - 匹配规则（照抄 Coda 的 LyricsMatching.swift）

static NSString *CodaNormKey(NSString *text) {
    if (text.length == 0) return @"";
    NSString *flat = CodaSimplified(text).lowercaseString;
    NSMutableString *out = [NSMutableString stringWithCapacity:flat.length];
    NSCharacterSet *keep = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < flat.length; i++) {
        unichar c = [flat characterAtIndex:i];
        if ([keep characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

static NSArray<NSString *> *CodaArtistKeys(NSString *text) {
    if (text.length == 0) return @[];
    NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@"/、,，;&＆"];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:sep]) {
        NSString *key = CodaNormKey(part);
        if (key.length > 0) [keys addObject:key];
    }
    return keys;
}

static NSString * const kVersionWords = @"live,现场,remix,伴奏,纯音乐,instrumental,dj,加速,降速,cover,翻唱,铃声";

/// 主标题（去掉所有括号段）+ 版本标签（括号里带 live/伴奏/remix… 的那些）
static void CodaTitleParts(NSString *title, NSString **outBase, NSString **outVersions) {
    NSString *base = @"";
    NSMutableArray<NSString *> *versions = [NSMutableArray array];
    if (title.length > 0) {
        NSMutableString *stripped = [NSMutableString string];
        NSUInteger i = 0, n = title.length;
        while (i < n) {
            unichar c = [title characterAtIndex:i];
            if (c != '(' && c != (unichar)0xFF08 && c != '[' && c != (unichar)0x3010) {
                [stripped appendFormat:@"%C", c];
                i++;
                continue;
            }
            NSUInteger j = i + 1;
            while (j < n) {
                unichar d = [title characterAtIndex:j];
                if (d == ')' || d == (unichar)0xFF09 || d == ']' || d == (unichar)0x3011) break;
                j++;
            }
            NSString *inner = (j > i + 1) ? [title substringWithRange:NSMakeRange(i + 1, j - i - 1)] : @"";
            NSString *innerKey = CodaNormKey(inner);
            for (NSString *word in [kVersionWords componentsSeparatedByString:@","]) {
                if (innerKey.length > 0 && [innerKey containsString:word]) {
                    [versions addObject:innerKey];
                    break;
                }
            }
            i = (j < n) ? j + 1 : j;
        }
        base = CodaNormKey(stripped);
    }
    [versions sortUsingSelector:@selector(compare:)];
    if (outBase) *outBase = base;
    if (outVersions) *outVersions = [versions componentsJoinedByString:@"|"];
}

/// 0 = 不是同一首；1 = 是；2 = 是但对方没写版本标签，得靠时长确认
static NSInteger CodaTitleMatch(NSString *found, NSString *own) {
    NSString *foundBase = @"", *foundVer = @"", *ownBase = @"", *ownVer = @"";
    CodaTitleParts(found, &foundBase, &foundVer);
    CodaTitleParts(own, &ownBase, &ownVer);
    if (foundBase.length == 0 || ownBase.length == 0) return 0;
    if (![foundBase isEqualToString:ownBase]) return 0;
    if ([foundVer isEqualToString:ownVer]) return 1;
    if (foundVer.length == 0 && [ownVer containsString:@"live"]) return 2;
    return 0;
}

static BOOL CodaArtistMatch(NSArray<NSString *> *candidateKeys, NSString *ownArtist) {
    NSArray<NSString *> *ownKeys = CodaArtistKeys(ownArtist);
    if (ownKeys.count == 0) return YES;
    if (candidateKeys.count == 0) return NO;
    for (NSString *key in candidateKeys) {
        if ([ownKeys containsObject:key]) return YES;
        for (NSString *ownKey in ownKeys) {
            if (ownKey.length >= 2 && ([key containsString:ownKey] || [ownKey containsString:key])) return YES;
        }
    }
    return NO;
}

static double CodaDurationTolerance(double duration) {
    if (duration <= 1.0) return 12.0;
    double tolerance = duration * 0.04;
    if (tolerance < 3.0) tolerance = 3.0;
    if (tolerance > 12.0) tolerance = 12.0;
    return tolerance;
}

/// 搜索用的歌名：把（Live）(伴奏) 这类括号全去掉
static NSString *CodaCleanSearchText(NSString *text) {
    if (text.length == 0) return @"";
    NSRegularExpression *re =
        [NSRegularExpression regularExpressionWithPattern:@"[（(\\[【][^）)\\]】]{0,44}[）)\\]】]"
                                                  options:0 error:NULL];
    NSString *out = re ? [re stringByReplacingMatchesInString:text options:0
                                                        range:NSMakeRange(0, text.length)
                                                 withTemplate:@""] : text;
    return [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 只取第一个歌手去搜（Coda 也是这么干的，整串带上去反而查不到）
static NSString *CodaFirstArtist(NSString *artist) {
    if (artist.length == 0) return @"";
    NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@"/、,，;&＆"];
    NSString *head = [[artist componentsSeparatedByCharactersInSet:sep] firstObject];
    return [head stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

#pragma mark - 锁屏写入（防止 App 改回去）

static void (*gOrigSetNowPlayingInfo)(id, SEL, id) = NULL;
static BOOL gInOurWrite = NO;

typedef void (^CodaSourceDone)(NSArray<CodaLyricLine *> *lines, NSString *sourceName);

@interface CodaLyricCenter : NSObject
+ (instancetype)shared;
- (void)install;
- (void)setSwitchOn:(BOOL)on;
- (BOOL)switchOn;
- (NSString *)statusText;
- (NSDictionary *)infoByApplyingLine:(NSDictionary *)info;
- (void)clearCache;
- (NSUInteger)cacheCount;
@end

static void CodaWriteNowPlaying(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return;
    BOOL previous = gInOurWrite;
    gInOurWrite = YES;
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
    gInOurWrite = previous;
}

static void CodaSetNowPlayingHook(id self, SEL _cmd, id info) {
    // v2.1 关键改动：**先改、再交给 App 的原始实现**，全程只写一次。
    // 以前是先调原实现（App 的“歌手 · 专辑”立刻上屏），再补写一句歌词
    // 盖回去 —— 两次写之间锁屏可能已经画了一帧，看起来就是“来回跳”。
    // 现在 App 那个值根本没有上屏的机会。
    NSDictionary *patched = nil;
    if (!gInOurWrite) patched = [[CodaLyricCenter shared] infoByApplyingLine:(NSDictionary *)info];
    if (gOrigSetNowPlayingInfo) gOrigSetNowPlayingInfo(self, _cmd, patched ?: info);
}

static void CodaInstallNowPlayingHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    id center = [MPNowPlayingInfoCenter defaultCenter];
    Class target = center ? object_getClass(center) : [MPNowPlayingInfoCenter class];
    Method setter = class_getInstanceMethod(target, @selector(setNowPlayingInfo:));
    if (!setter) setter = class_getInstanceMethod([MPNowPlayingInfoCenter class],
                                                  @selector(setNowPlayingInfo:));
    if (!setter) return;
    gOrigSetNowPlayingInfo = (void (*)(id, SEL, id))method_getImplementation(setter);
    method_setImplementation(setter, (IMP)CodaSetNowPlayingHook);
}

#pragma mark - 歌词中心

@interface CodaLyricCenter ()
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, strong) NSArray<CodaLyricLine *> *lines;
@property (nonatomic, copy) NSString *linesTitle;      // 手上这份歌词是谁的
@property (nonatomic, copy) NSString *lastTitle;       // 上一 tick 正在播的歌
@property (nonatomic, copy) NSString *sourceHost;
@property (nonatomic, assign) NSInteger currentIndex;
@property (nonatomic, copy) NSString *writtenLine;     // 我们最后写进去的那句
@property (nonatomic, copy) NSString *savedArtist;     // App 自己的“歌手 · 专辑”
@property (nonatomic, copy) NSString *fetchTitle;                // 正在查的这首
@property (nonatomic, copy) NSString *fetchArtist;               // 这首的歌手
@property (nonatomic, assign) double fetchDuration;              // 这首的时长
@property (nonatomic, strong) NSArray<NSString *> *sourceQueue;  // 这次要按顺序试的源
@property (nonatomic, assign) NSInteger sourceCursor;
@property (nonatomic, assign) double lyricOffset;      // 歌词时间偏移（正=延后）
@property (nonatomic, copy) NSString *lyricLineMode;      // 歌词写哪一行：title / artist
@property (nonatomic, copy) NSString *writtenSubtitle;      // 歌名行模式下我们写进副标题的那串
@property (nonatomic, copy) NSString *writtenTitleLine;    // 歌名行模式下我们写进歌名的那句（识别用）
@property (nonatomic, assign) double anchorElapsed;
@property (nonatomic, assign) NSTimeInterval anchorHostTime;
@property (nonatomic, strong) NSTimer *clock;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *cache;
@property (nonatomic, strong) NSMutableSet<NSString *> *fetchAttempts;
@property (nonatomic, assign) BOOL installed;
// 下面这些在 @implementation 里定义，先声明一次，免得调用在前时报找不到方法。
- (void)startClock;
- (void)stopClock;
- (void)tick;
- (void)restoreSubtitle;
- (void)loadCache;
- (void)saveCache;
- (void)remember:(NSArray<CodaLyricLine *> *)lines title:(NSString *)title;
- (BOOL)adoptCachedForTitle:(NSString *)title;
- (void)resolveTrackTitle:(NSString *)title;
- (NSInteger)indexForPosition:(double)position;
- (void)fetchLyricsForTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration;
- (void)runNextSource;
- (void)queryLRCLibTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration done:(CodaSourceDone)done;
- (void)lrclibSearchTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration allowRetry:(BOOL)allowRetry done:(CodaSourceDone)done;
- (void)queryNeteaseTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration done:(CodaSourceDone)done;
- (void)neteaseSearchTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration allowRetry:(BOOL)allowRetry done:(CodaSourceDone)done;
- (void)neteaseLyricID:(NSNumber *)songID title:(NSString *)title done:(CodaSourceDone)done;
- (void)queryQQTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration done:(CodaSourceDone)done;
- (void)qqSearchTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration allowRetry:(BOOL)allowRetry done:(CodaSourceDone)done;
- (void)qqLyricMid:(NSString *)mid title:(NSString *)title done:(CodaSourceDone)done;
- (NSArray<NSString *> *)sourceOrder;
- (void)setSourceOrder:(NSArray<NSString *> *)order;
- (BOOL)sourceKnown:(NSString *)key;
- (BOOL)isSourceEnabled:(NSString *)key;
- (void)setSource:(NSString *)key enabled:(BOOL)enabled;
- (NSArray<NSString *> *)activeSources;
- (void)adjustLyricOffsetBy:(double)delta;
- (void)resetLyricOffset;
- (NSString *)lyricOffsetText;
- (BOOL)isTitleLineMode;
- (NSString *)subtitleForTitle:(NSString *)songTitle artist:(NSString *)artist;
- (void)setLyricLineMode:(NSString *)mode;
- (void)adoptLines:(NSArray<CodaLyricLine *> *)lines title:(NSString *)title source:(NSString *)source;
@end

@implementation CodaLyricCenter

+ (instancetype)shared {
    static CodaLyricCenter *center = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        center = [[CodaLyricCenter alloc] init];
        id stored = [[NSUserDefaults standardUserDefaults] objectForKey:kLyricEnabledKey];
        center.enabled = stored ? [stored boolValue] : YES;   // 默认开
        center.currentIndex = -1;
        center.lyricOffset = [[NSUserDefaults standardUserDefaults] doubleForKey:kTimeOffsetKey];
        NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:kLyricLineModeKey];
        center.lyricLineMode = ([mode isEqualToString:@"artist"] ? @"artist" : @"title");   // 默认歌名行
        center.cache = [NSMutableArray array];
        center.fetchAttempts = [NSMutableSet set];
        [center loadCache];
    });
    return center;
}

- (void)install {
    if (self.installed) return;
    self.installed = YES;
    CodaInstallNowPlayingHook();
    if (self.enabled) [self startClock];
}

- (BOOL)switchOn { return self.enabled; }

- (void)setSwitchOn:(BOOL)on {
    self.enabled = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:kLyricEnabledKey];
    if (on) {
        [self startClock];
    } else {
        [self stopClock];
        [self restoreSubtitle];
    }
}

- (void)startClock {
    if (self.clock) return;
    self.clock = [NSTimer timerWithTimeInterval:0.25
                                         target:self
                                       selector:@selector(tick)
                                       userInfo:nil
                                        repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.clock forMode:NSRunLoopCommonModes];
}

- (void)stopClock {
    [self.clock invalidate];
    self.clock = nil;
}

#pragma mark 缓存（内存 + 沙盒，最多 12 首）

static NSString *CodaCachePath(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    return [(dirs.firstObject ?: NSTemporaryDirectory())
            stringByAppendingPathComponent:@"CodaLyricCache.json"];
}

- (void)loadCache {
    NSData *data = [NSData dataWithContentsOfFile:CodaCachePath()];
    if (data.length == 0) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSArray class]]) return;
    for (id entry in (NSArray *)json) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        double d = [entry[@"d"] doubleValue];
        NSArray *rawLines = entry[@"lines"];
        if (d <= 1.0 || ![rawLines isKindOfClass:[NSArray class]] || rawLines.count < 3) continue;
        NSMutableArray<CodaLyricLine *> *lines = [NSMutableArray array];
        for (id rawLine in rawLines) {
            if (![rawLine isKindOfClass:[NSDictionary class]]) continue;
            NSString *text = rawLine[@"x"];
            if (![text isKindOfClass:[NSString class]] || text.length == 0) continue;
            CodaLyricLine *line = [[CodaLyricLine alloc] init];
            line.time = [rawLine[@"t"] doubleValue];
            line.text = text;
            [lines addObject:line];
        }
        if (lines.count < 3) continue;
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        dict[@"d"] = @(d);
        dict[@"lines"] = lines;
        if ([entry[@"title"] isKindOfClass:[NSString class]]) dict[@"title"] = entry[@"title"];
        [self.cache addObject:dict];
    }
}

- (void)saveCache {
    if (self.cache.count == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:CodaCachePath() error:NULL];
        return;
    }
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *entry in self.cache) {
        NSArray<CodaLyricLine *> *lines = entry[@"lines"];
        if (![lines isKindOfClass:[NSArray class]]) continue;
        NSMutableArray *rawLines = [NSMutableArray array];
        for (CodaLyricLine *line in lines) {
            if (line.text.length == 0) continue;
            [rawLines addObject:@{ @"t": @(line.time), @"x": line.text }];
        }
        if (rawLines.count < 3) continue;
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        dict[@"d"] = entry[@"d"] ?: @0.0;
        if ([entry[@"title"] isKindOfClass:[NSString class]]) dict[@"title"] = entry[@"title"];
        dict[@"lines"] = rawLines;
        [out addObject:dict];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:out options:0 error:NULL];
    if (data.length > 0) [data writeToFile:CodaCachePath() atomically:YES];
}

/// 清空歌词缓存（内存 + Caches/CodaLyricCache.json）
- (void)clearCache {
    [self.cache removeAllObjects];
    [[NSFileManager defaultManager] removeItemAtPath:CodaCachePath() error:NULL];
}

/// 缓存里有几首歌
- (NSUInteger)cacheCount {
    return self.cache.count;
}

- (void)remember:(NSArray<CodaLyricLine *> *)lines title:(NSString *)title {
    if (lines.count == 0 || title.length == 0) return;
    double d = lines.lastObject.time;
    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
    entry[@"d"] = @(d);
    entry[@"lines"] = lines;
    entry[@"title"] = title;
    for (NSUInteger i = 0; i < self.cache.count; i++) {
        NSString *existing = self.cache[i][@"title"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:title]) {
            self.cache[i] = entry;
            [self saveCache];
            return;
        }
    }
    [self.cache addObject:entry];
    while (self.cache.count > 12) [self.cache removeObjectAtIndex:0];
    [self saveCache];
}

- (BOOL)adoptCachedForTitle:(NSString *)title {
    if (title.length == 0) return NO;
    for (NSDictionary *entry in self.cache) {
        NSString *cachedTitle = entry[@"title"];
        if ([cachedTitle isKindOfClass:[NSString class]] && [cachedTitle isEqualToString:title]) {
            [self adoptLines:entry[@"lines"] title:title source:@"缓存"];
            return YES;
        }
    }
    return NO;
}

#pragma mark 换歌判定

/// 换歌后：手上这份是不是新歌的？不是就丢（这是“切歌后还在播上一首”的根因）。
- (void)resolveTrackTitle:(NSString *)title {
    if (self.lines.count > 0 && [self.linesTitle isEqualToString:title]) return;
    if ([self adoptCachedForTitle:title]) return;
    if (self.lines.count > 0) {
        [self restoreSubtitle];
        self.lines = nil;
        self.linesTitle = nil;
        self.writtenLine = nil;
        self.writtenSubtitle = nil;
        self.writtenTitleLine = nil;
        self.savedArtist = nil;
        self.currentIndex = -1;
    }
}

#pragma mark 时钟

- (NSInteger)indexForPosition:(double)position {
    NSInteger found = -1;
    for (NSUInteger i = 0; i < self.lines.count; i++) {
        if (self.lines[i].time <= position + 0.05) found = (NSInteger)i;
        else break;
    }
    return found;
}

- (void)tick {
    if (!self.enabled) return;
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    if (![info isKindOfClass:[NSDictionary class]] || info.count == 0) return;
    id titleValue = info[MPMediaItemPropertyTitle];
    if (![titleValue isKindOfClass:[NSString class]] || [(NSString *)titleValue length] == 0) return;
    NSString *rawTitle = titleValue;
    // 歌名行模式下，歌名那一行已经被我们换成歌词了 —— 别把歌词当歌名。
    BOOL titleIsOurLine = (self.writtenTitleLine.length > 0 &&
                          [rawTitle isEqualToString:self.writtenTitleLine]);
    NSString *title = titleIsOurLine ? (self.lastTitle ?: rawTitle) : rawTitle;
    id durationValue = info[MPMediaItemPropertyPlaybackDuration];
    double duration = [durationValue isKindOfClass:[NSNumber class]] ? [durationValue doubleValue] : 0.0;

    if (![title isEqualToString:self.lastTitle ?: @""]) {
        self.lastTitle = title;
        [self resolveTrackTitle:title];
    }

    if (self.lines.count == 0) {
        id artistValue = info[MPMediaItemPropertyArtist];
        NSString *artist = [artistValue isKindOfClass:[NSString class]] ? artistValue : @"";
        if (self.writtenSubtitle.length > 0 && [artist isEqualToString:self.writtenSubtitle]) {
            artist = self.savedArtist ?: @"";
        }
        [self fetchLyricsForTitle:title artist:artist duration:duration];
        return;
    }

    id elapsedValue = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
    id rateValue = info[MPNowPlayingInfoPropertyPlaybackRate];
    double elapsed = [elapsedValue isKindOfClass:[NSNumber class]] ? [elapsedValue doubleValue] : 0.0;
    double rate = [rateValue isKindOfClass:[NSNumber class]] ? [rateValue doubleValue] : 0.0;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.anchorHostTime <= 0 || fabs(elapsed - self.anchorElapsed) > 0.25) {
        self.anchorElapsed = elapsed;
        self.anchorHostTime = now;
    }
    double position = self.anchorElapsed;
    if (rate > 0) position += (now - self.anchorHostTime) * rate;

    NSInteger index = [self indexForPosition:position - self.lyricOffset];
    if (index < 0) return;
    NSString *line = self.lines[(NSUInteger)index].text;
    if (line.length == 0) return;

    id artistValue = info[MPMediaItemPropertyArtist];
    NSString *artist = [artistValue isKindOfClass:[NSString class]] ? artistValue : nil;
    BOOL artistIsOurSubtitle = (self.writtenSubtitle.length > 0 && [artist isEqualToString:self.writtenSubtitle]);
    BOOL artistIsOurLine = (self.writtenLine.length > 0 && [artist isEqualToString:self.writtenLine]);
    if (!artistIsOurSubtitle && !artistIsOurLine) {
        self.savedArtist = artist;          // App 自己的副标题，还原时要用
    }
    self.currentIndex = index;

    if ([self isTitleLineMode]) {
        // 歌名行 = 歌词；副标题行 = “歌名 — 歌手名”。
        NSString *subtitle = [self subtitleForTitle:title artist:self.savedArtist];
        id nowTitle = info[MPMediaItemPropertyTitle];
        id nowArtist = info[MPMediaItemPropertyArtist];
        if ([nowTitle isEqual:line] && [nowArtist isEqual:subtitle]) {
            self.writtenLine = line;
            self.writtenSubtitle = subtitle;
            return;
        }
        NSMutableDictionary *mutable = [info mutableCopy];
        mutable[MPMediaItemPropertyTitle] = line;
        mutable[MPMediaItemPropertyArtist] = subtitle;
        CodaWriteNowPlaying(mutable);
        self.writtenLine = line;
        self.writtenSubtitle = subtitle;
        self.writtenTitleLine = line;
        return;
    }

    if ([artist isEqualToString:line]) {
        self.writtenLine = line;
        return;
    }
    NSMutableDictionary *mutable = [info mutableCopy];
    mutable[MPMediaItemPropertyArtist] = line;
    CodaWriteNowPlaying(mutable);
    self.writtenLine = line;
}
/// App（或任何别人）要写 nowPlayingInfo 时先问一句：要不要换成歌词？
/// 返回 nil 表示照原样写；返回字典表示用改好的这份写。
- (NSDictionary *)infoByApplyingLine:(NSDictionary *)info {
    if (!self.enabled) return nil;
    if (self.lines.count == 0 || self.writtenLine.length == 0) return nil;
    if (![info isKindOfClass:[NSDictionary class]] || info.count == 0) return nil;
    id titleValue = info[MPMediaItemPropertyTitle];
    if (![titleValue isKindOfClass:[NSString class]] || [(NSString *)titleValue length] == 0) return nil;
    NSString *rawTitle = titleValue;
    BOOL titleIsOurLine = [rawTitle isEqualToString:self.writtenLine];
    NSString *songTitle = titleIsOurLine ? (self.lastTitle ?: @"") : rawTitle;
    if (self.lastTitle.length > 0 && ![songTitle isEqualToString:self.lastTitle]) return nil;

    if ([self isTitleLineMode]) {
        if (songTitle.length == 0) songTitle = self.lastTitle ?: @"";
        id artistValue = info[MPMediaItemPropertyArtist];
        NSString *subtitle = [self subtitleForTitle:songTitle artist:self.savedArtist];
        if (titleIsOurLine && [artistValue isKindOfClass:[NSString class]] &&
            [artistValue isEqualToString:subtitle]) return nil;      // 已经是我们要的样子
        if ([artistValue isKindOfClass:[NSString class]] &&
            ![artistValue isEqualToString:self.writtenSubtitle]) {
            self.savedArtist = artistValue;                         // 记下 App 自己的副标题
            subtitle = [self subtitleForTitle:songTitle artist:self.savedArtist];
        }
        self.writtenSubtitle = subtitle;
        self.writtenTitleLine = self.writtenLine;
        NSMutableDictionary *mutable = [info mutableCopy];
        mutable[MPMediaItemPropertyTitle] = self.writtenLine;
        mutable[MPMediaItemPropertyArtist] = subtitle;
        return mutable;
    }

    id artistValue = info[MPMediaItemPropertyArtist];
    if ([artistValue isKindOfClass:[NSString class]] &&
        [artistValue isEqualToString:self.writtenLine]) return nil;   // 已经是歌词了
    // 顺手存下 App 自己的“歌手 · 专辑”，关开关时还原用。
    self.savedArtist = [artistValue isKindOfClass:[NSString class]] ? artistValue : nil;
    NSMutableDictionary *mutable = [info mutableCopy];
    mutable[MPMediaItemPropertyArtist] = self.writtenLine;
    return mutable;
}

- (void)restoreSubtitle {
    if (self.writtenLine.length == 0 && self.writtenTitleLine.length == 0) return;
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    if ([info isKindOfClass:[NSDictionary class]] && info.count > 0) {
        id artistValue = info[MPMediaItemPropertyArtist];
        id titleValue = info[MPMediaItemPropertyTitle];
        BOOL artistIsOurs = (self.writtenLine.length > 0 && [artistValue isEqual:self.writtenLine]) ||
            (self.writtenSubtitle.length > 0 && [artistValue isEqual:self.writtenSubtitle]);
        BOOL titleIsOurs = (self.writtenTitleLine.length > 0 && [titleValue isEqual:self.writtenTitleLine]);
        if (artistIsOurs || titleIsOurs) {
            NSMutableDictionary *mutable = [info mutableCopy];
            if (artistIsOurs) {
                if (self.savedArtist.length > 0) mutable[MPMediaItemPropertyArtist] = self.savedArtist;
                else [mutable removeObjectForKey:MPMediaItemPropertyArtist];
            }
            if (titleIsOurs && self.lastTitle.length > 0) {
                mutable[MPMediaItemPropertyTitle] = self.lastTitle;
            }
            CodaWriteNowPlaying(mutable);
        }
    }
    self.writtenLine = nil;
    self.writtenSubtitle = nil;
    self.writtenTitleLine = nil;
}

#pragma mark 歌词写哪一行

- (BOOL)isTitleLineMode {
    return ![self.lyricLineMode isEqualToString:@"artist"];
}

/// 副标题行：“歌名 — 歌手名”；没有歌手就只写歌名。
- (NSString *)subtitleForTitle:(NSString *)songTitle artist:(NSString *)artist {
    NSString *name = songTitle ?: @"";
    NSString *singer = artist ?: @"";
    // App 原来的副标题常是“歌手 · 专辑”，只取歌手那一段。
    NSArray<NSString *> *seps = @[ @" · ", @"·", @" - " ];
    for (NSString *sep in seps) {
        NSRange r = [singer rangeOfString:sep];
        if (r.location != NSNotFound) {
            singer = [singer substringToIndex:r.location];
            break;
        }
    }
    singer = [singer stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (name.length == 0) return singer;
    if (singer.length == 0) return name;
    return [NSString stringWithFormat:@"%@ — %@", name, singer];
}

- (void)setLyricLineMode:(NSString *)mode {
    NSString *value = [mode isEqualToString:@"artist"] ? @"artist" : @"title";
    if ([value isEqualToString:self.lyricLineMode ?: @""]) return;
    _lyricLineMode = value;
    [[NSUserDefaults standardUserDefaults] setObject:value forKey:kLyricLineModeKey];
    // 先把 App 自己的歌名 / 副标题放回去，下一拍再按新模式写。
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    if ([info isKindOfClass:[NSDictionary class]] && info.count > 0) {
        NSMutableDictionary *mutable = [info mutableCopy];
        if (self.lastTitle.length > 0) mutable[MPMediaItemPropertyTitle] = self.lastTitle;
        if (self.savedArtist.length > 0) mutable[MPMediaItemPropertyArtist] = self.savedArtist;
        CodaWriteNowPlaying(mutable);
    }
    self.writtenLine = nil;
    self.writtenSubtitle = nil;
    self.writtenTitleLine = nil;
}
#pragma mark 歌词来源：列表 / 开关 / 顺序


static NSArray<NSDictionary *> *CodaSourceCatalog(void) {
    static NSArray<NSDictionary *> *list = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        list = @[ @{ @"key": @"lrclib",  @"name": @"lrclib.net" },
                  @{ @"key": @"netease", @"name": @"网易云音乐" },
                  @{ @"key": @"qq",      @"name": @"QQ 音乐" } ];
    });
    return list;
}

static NSString *CodaSourceDisplayName(NSString *key) {
    for (NSDictionary *item in CodaSourceCatalog()) {
        if ([item[@"key"] isEqualToString:key]) return item[@"name"];
    }
    return key ?: @"?";
}

- (BOOL)sourceKnown:(NSString *)key {
    if (key.length == 0) return NO;
    for (NSDictionary *item in CodaSourceCatalog()) {
        if ([item[@"key"] isEqualToString:key]) return YES;
    }
    return NO;
}

/// 保存的顺序；新增的源自动补在末尾。
- (NSArray<NSString *> *)sourceOrder {
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kSourceOrderKey];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    if ([saved isKindOfClass:[NSArray class]]) {
        for (id key in saved) {
            if (![key isKindOfClass:[NSString class]]) continue;
            if (![self sourceKnown:key]) continue;
            if ([order containsObject:key]) continue;
            [order addObject:key];
        }
    }
    for (NSDictionary *item in CodaSourceCatalog()) {
        if (![order containsObject:item[@"key"]]) [order addObject:item[@"key"]];
    }
    return order;
}

- (void)setSourceOrder:(NSArray<NSString *> *)order {
    [[NSUserDefaults standardUserDefaults] setObject:order ?: @[] forKey:kSourceOrderKey];
}

- (BOOL)isSourceEnabled:(NSString *)key {
    NSDictionary *map = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kSourceEnabledKey];
    NSNumber *value = [map isKindOfClass:[NSDictionary class]] ? map[key] : nil;
    return value ? value.boolValue : YES;      // 默认全开
}

- (void)setSource:(NSString *)key enabled:(BOOL)enabled {
    if (key.length == 0) return;
    NSDictionary *map = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kSourceEnabledKey];
    NSMutableDictionary *mutable = [map isKindOfClass:[NSDictionary class]]
        ? [map mutableCopy] : [NSMutableDictionary dictionary];
    mutable[key] = @(enabled);
    [[NSUserDefaults standardUserDefaults] setObject:mutable forKey:kSourceEnabledKey];
}

/// 这次真正要按顺序试的源（开着的那种）。
- (NSArray<NSString *> *)activeSources {
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (NSString *key in [self sourceOrder]) {
        if ([self isSourceEnabled:key]) [list addObject:key];
    }
    return list;
}

#pragma mark 歌词时间微调

/// 正数 = 歌词延后（慢一点），负数 = 歌词提前（快一点）。
- (void)adjustLyricOffsetBy:(double)delta {
    double value = self.lyricOffset + delta;
    if (value > 30.0) value = 30.0;
    if (value < -30.0) value = -30.0;
    // 避免 -0.0 这种难看的显示
    if (fabs(value) < 0.01) value = 0.0;
    self.lyricOffset = value;
    [[NSUserDefaults standardUserDefaults] setDouble:value forKey:kTimeOffsetKey];
    self.writtenLine = nil;          // 下一拍立刻按新偏移重算
}

- (void)resetLyricOffset {
    self.lyricOffset = 0.0;
    [[NSUserDefaults standardUserDefaults] setDouble:0.0 forKey:kTimeOffsetKey];
    self.writtenLine = nil;
}

- (NSString *)lyricOffsetText {
    double value = self.lyricOffset;
    if (fabs(value) < 0.01) return @"无偏移";
    if (value > 0) return [NSString stringWithFormat:@"慢 %.1f 秒（歌词延后）", value];
    return [NSString stringWithFormat:@"快 %.1f 秒（歌词提前）", -value];
}

#pragma mark 按顺序查歌词

- (void)fetchLyricsForTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration {
    if (title.length == 0) return;
    if (self.fetchAttempts.count > 80) [self.fetchAttempts removeAllObjects];
    NSArray<NSString *> *queue = [self activeSources];
    if (queue.count == 0) return;
    self.fetchTitle = title;
    self.fetchArtist = artist;
    self.fetchDuration = duration;
    self.sourceQueue = queue;
    self.sourceCursor = 0;
    [self runNextSource];
}

/// 试下一个源；全都失败就放弃（下次切回来会重试）。
- (void)runNextSource {
    if (self.sourceCursor >= (NSInteger)self.sourceQueue.count) {
        self.sourceQueue = nil;
        return;
    }
    NSString *key = self.sourceQueue[(NSUInteger)self.sourceCursor];
    self.sourceCursor += 1;
    NSString *title = self.fetchTitle;
    NSString *artist = self.fetchArtist;
    double duration = self.fetchDuration;
    if (title.length == 0) return;

    __weak typeof(self) weakSelf = self;
    CodaSourceDone done = ^(NSArray<CodaLyricLine *> *lines, NSString *sourceName) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CodaLyricCenter *center = weakSelf;
            if (!center) return;
            if (![center.fetchTitle isEqualToString:title]) return;   // 已经切歌，结果作废
            if (lines.count >= 3) {
                [center adoptLines:lines title:title
                            source:sourceName.length ? sourceName : CodaSourceDisplayName(key)];
                return;
            }
            [center runNextSource];
        });
    };

    if ([key isEqualToString:@"lrclib"]) {
        [self queryLRCLibTitle:title artist:artist duration:duration done:done];
    } else if ([key isEqualToString:@"netease"]) {
        [self queryNeteaseTitle:title artist:artist duration:duration done:done];
    } else if ([key isEqualToString:@"qq"]) {
        [self queryQQTitle:title artist:artist duration:duration done:done];
    } else {
        [self runNextSource];
    }
}

static NSURLSession *CodaSourceSession(void) {
    return [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]];
}

static void CodaRunOnMain(dispatch_block_t block) {
    dispatch_async(dispatch_get_main_queue(), block);
}

#pragma mark 源 1：lrclib.net

- (void)queryLRCLibTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration done:(CodaSourceDone)done {
    [self lrclibSearchTitle:title artist:artist duration:duration allowRetry:YES done:done];
}

- (void)lrclibSearchTitle:(NSString *)title
                   artist:(NSString *)artist
                 duration:(double)duration
               allowRetry:(BOOL)allowRetry
                     done:(CodaSourceDone)done {
    NSString *cleanTitle = CodaCleanSearchText(title);
    NSString *cleanArtist = CodaFirstArtist(CodaCleanSearchText(artist));
    if (cleanTitle.length == 0) { done(nil, nil); return; }
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://lrclib.net/api/search"];
    if (!comp) { done(nil, nil); return; }
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    if (cleanArtist.length > 0) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"artist_name" value:cleanArtist]];
    }
    [items addObject:[NSURLQueryItem queryItemWithName:@"track_name" value:cleanTitle]];
    comp.queryItems = items;
    if (!comp.URL) { done(nil, nil); return; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comp.URL];
    req.timeoutInterval = 8.0;
    [req setValue:@"CodaLyric/5.0 (dylib)" forHTTPHeaderField:@"User-Agent"];
    __weak typeof(self) weakSelf = self;
    [[CodaSourceSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        CodaRunOnMain(^{
            CodaLyricCenter *center = weakSelf;
            if (!center) return;
            id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            NSArray *results = [json isKindOfClass:[NSArray class]] ? json : nil;
            if (results.count == 0) {
                if (allowRetry && cleanArtist.length > 0) {
                    [center lrclibSearchTitle:title artist:@"" duration:duration allowRetry:NO done:done];
                } else {
                    done(nil, nil);
                }
                return;
            }
            NSDictionary *bestSynced = nil, *bestPlain = nil;
            double bestSyncedScore = -1e9, bestPlainScore = -1e9;
            double tolerance = CodaDurationTolerance(duration);
            for (id item in results) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *dict = item;
                NSString *resultTitle = [dict[@"trackName"] isKindOfClass:[NSString class]] ? dict[@"trackName"] : @"";
                NSInteger titleMatch = CodaTitleMatch(resultTitle, title);
                if (titleMatch == 0) continue;
                double d = [dict[@"duration"] isKindOfClass:[NSNumber class]] ? [dict[@"duration"] doubleValue] : 0.0;
                double diff = (d > 1.0 && duration > 1.0) ? fabs(d - duration) : -1.0;
                if (diff >= 0 && diff > tolerance) continue;
                if (titleMatch == 2 && !(diff >= 0 && diff <= 2.0)) continue;
                NSString *resultArtist = [dict[@"artistName"] isKindOfClass:[NSString class]] ? dict[@"artistName"] : @"";
                BOOL artistOK = CodaArtistMatch(CodaArtistKeys(resultArtist), artist);
                double score = 40.0 + (titleMatch == 1 ? 4.0 : 0.0) + (artistOK ? 30.0 : 0.0);
                if (diff >= 0) score += (tolerance - diff) * 2.0;
                NSString *synced = dict[@"syncedLyrics"];
                NSString *plain = dict[@"plainLyrics"];
                if ([synced isKindOfClass:[NSString class]] && synced.length > 20 && score > bestSyncedScore) {
                    bestSyncedScore = score;
                    bestSynced = dict;
                }
                if ([plain isKindOfClass:[NSString class]] && plain.length > 20 && score > bestPlainScore) {
                    bestPlainScore = score;
                    bestPlain = dict;
                }
            }
            NSArray<CodaLyricLine *> *lines = bestSynced ? CodaParseLRC(bestSynced[@"syncedLyrics"]) : nil;
            if (lines.count < 3 && bestPlain) {
                lines = CodaLinesFromPlainText(bestPlain[@"plainLyrics"], duration);
            }
            if (lines.count < 3) { done(nil, nil); return; }
            done(lines, @"lrclib.net");
        });
    }] resume];
}

#pragma mark 源 2：网易云音乐

- (void)queryNeteaseTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration done:(CodaSourceDone)done {
    [self neteaseSearchTitle:title artist:artist duration:duration allowRetry:YES done:done];
}

- (void)neteaseSearchTitle:(NSString *)title
                    artist:(NSString *)artist
                  duration:(double)duration
                allowRetry:(BOOL)allowRetry
                      done:(CodaSourceDone)done {
    NSString *keyword = CodaCleanSearchText(title);
    NSString *first = CodaFirstArtist(CodaCleanSearchText(artist));
    if (first.length > 0) keyword = [keyword stringByAppendingFormat:@" %@", first];
    if (keyword.length == 0) { done(nil, nil); return; }
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://music.163.com/api/search/get/web"];
    if (!comp) { done(nil, nil); return; }
    comp.queryItems = @[ [NSURLQueryItem queryItemWithName:@"s" value:keyword],
                         [NSURLQueryItem queryItemWithName:@"type" value:@"1"],
                         [NSURLQueryItem queryItemWithName:@"limit" value:@"20"] ];
    if (!comp.URL) { done(nil, nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comp.URL];
    req.timeoutInterval = 8.0;
    [req setValue:@"CodaLyric/5.0 (dylib)" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"https://music.163.com/" forHTTPHeaderField:@"Referer"];
    __weak typeof(self) weakSelf = self;
    [[CodaSourceSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        CodaRunOnMain(^{
            CodaLyricCenter *center = weakSelf;
            if (!center) return;
            id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            NSDictionary *result = [json isKindOfClass:[NSDictionary class]] ? json[@"result"] : nil;
            NSArray *songs = [result isKindOfClass:[NSDictionary class]] ? result[@"songs"] : nil;
            NSNumber *bestID = nil;
            if (![songs isKindOfClass:[NSArray class]] || songs.count == 0) {
                if (allowRetry && first.length > 0) {
                    [center neteaseSearchTitle:title artist:@"" duration:duration allowRetry:NO done:done];
                } else {
                    done(nil, nil);
                }
                return;
            }
            double tolerance = CodaDurationTolerance(duration);
            double bestScore = -1e9;
            for (id item in songs) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *song = item;
                NSString *songName = [song[@"name"] isKindOfClass:[NSString class]] ? song[@"name"] : @"";
                NSInteger titleMatch = CodaTitleMatch(songName, title);
                if (titleMatch == 0) continue;
                double songDuration = [song[@"duration"] isKindOfClass:[NSNumber class]]
                    ? [song[@"duration"] doubleValue] / 1000.0 : 0.0;
                double diff = (songDuration > 1.0 && duration > 1.0) ? fabs(songDuration - duration) : -1.0;
                if (diff >= 0 && diff > tolerance) continue;
                NSMutableArray<NSString *> *artistKeys = [NSMutableArray array];
                NSArray *artists = [song[@"artists"] isKindOfClass:[NSArray class]] ? song[@"artists"] : @[];
                for (id a in artists) {
                    if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isKindOfClass:[NSString class]]) {
                        [artistKeys addObjectsFromArray:CodaArtistKeys(a[@"name"])];
                    }
                }
                BOOL artistOK = CodaArtistMatch(artistKeys, artist);
                double score = 40.0 + (titleMatch == 1 ? 4.0 : 0.0) + (artistOK ? 30.0 : 0.0);
                if (diff >= 0) score += (tolerance - diff) * 2.0;
                NSNumber *songID = [song[@"id"] isKindOfClass:[NSNumber class]] ? song[@"id"] : nil;
                if (songID && score > bestScore) {
                    bestScore = score;
                    bestID = songID;
                }
            }
            if (!bestID) {
                if (allowRetry && first.length > 0) {
                    [center neteaseSearchTitle:title artist:@"" duration:duration allowRetry:NO done:done];
                } else {
                    done(nil, nil);
                }
                return;
            }
            [center neteaseLyricID:bestID title:title done:done];
        });
    }] resume];
}

- (void)neteaseLyricID:(NSNumber *)songID title:(NSString *)title done:(CodaSourceDone)done {
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://music.163.com/api/song/lyric"];
    if (!comp) { done(nil, nil); return; }
    comp.queryItems = @[ [NSURLQueryItem queryItemWithName:@"id" value:songID.stringValue],
                         [NSURLQueryItem queryItemWithName:@"lv" value:@"-1"],
                         [NSURLQueryItem queryItemWithName:@"kv" value:@"-1"] ];
    if (!comp.URL) { done(nil, nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comp.URL];
    req.timeoutInterval = 8.0;
    [req setValue:@"CodaLyric/5.0 (dylib)" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"https://music.163.com/" forHTTPHeaderField:@"Referer"];
    [[CodaSourceSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        CodaRunOnMain(^{
            id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            NSDictionary *lrcDict = [json isKindOfClass:[NSDictionary class]] ? json[@"lrc"] : nil;
            NSString *lrc = [lrcDict isKindOfClass:[NSDictionary class]] ? lrcDict[@"lyric"] : nil;
            NSArray<CodaLyricLine *> *lines = CodaParseLRC(lrc);
            if (lines.count < 3) { done(nil, nil); return; }
            done(lines, @"网易云音乐");
        });
    }] resume];
}

#pragma mark 源 3：QQ 音乐

/// QQ 返回的歌词是 base64 + HTML 转义，先解开再解析。
static NSString *CodaUnescapeHTML(NSString *text) {
    if (text.length == 0) return @"";
    NSString *s = text;
    s = [s stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    s = [s stringByReplacingOccurrencesOfString:@"&lt;" withString:@"<"];
    s = [s stringByReplacingOccurrencesOfString:@"&gt;" withString:@">"];
    s = [s stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""];
    s = [s stringByReplacingOccurrencesOfString:@"&apos;" withString:@"'"];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"&#(x?)([0-9A-Fa-f]+);"
                                                                       options:0 error:NULL];
    if (!re) return s;
    NSArray<NSTextCheckingResult *> *matches = [re matchesInString:s options:0 range:NSMakeRange(0, s.length)];
    NSMutableString *out = [s mutableCopy];
    for (NSTextCheckingResult *m in [matches reverseObjectEnumerator]) {
        NSString *hexFlag = [s substringWithRange:[m rangeAtIndex:1]];
        NSString *digits = [s substringWithRange:[m rangeAtIndex:2]];
        unsigned int code = 0;
        NSScanner *scanner = [NSScanner scannerWithString:digits];
        if (hexFlag.length > 0) {
            [scanner scanHexInt:&code];
        } else {
            NSInteger dec = 0;
            [scanner scanInteger:&dec];
            code = (dec > 0 && dec <= 0x10FFFF) ? (unsigned int)dec : 0;
        }
        if (code > 0 && code <= 0x10FFFF) {
            unichar ch = (unichar)code;
            NSString *replacement = [NSString stringWithCharacters:&ch length:1];
            if (replacement) [out replaceCharactersInRange:m.range withString:replacement];
        }
    }
    return out;
}

/// QQ 有时会套一层 JSONP 回调，剥掉再解析。
static id CodaJSONFromLooseData(NSData *data) {
    if (data.length == 0) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (json) return json;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text.length == 0) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (text.length == 0) return nil;
    NSRange open = [text rangeOfString:@"{"];
    NSRange close = [text rangeOfString:@"}" options:NSBackwardsSearch];
    if (open.location == NSNotFound || close.location == NSNotFound || close.location <= open.location) return nil;
    NSRange span = NSMakeRange(open.location, close.location - open.location + 1);
    NSData *inner = [[text substringWithRange:span] dataUsingEncoding:NSUTF8StringEncoding];
    return inner.length ? [NSJSONSerialization JSONObjectWithData:inner options:0 error:NULL] : nil;
}

- (void)queryQQTitle:(NSString *)title artist:(NSString *)artist duration:(double)duration done:(CodaSourceDone)done {
    [self qqSearchTitle:title artist:artist duration:duration allowRetry:YES done:done];
}

- (void)qqSearchTitle:(NSString *)title
               artist:(NSString *)artist
             duration:(double)duration
           allowRetry:(BOOL)allowRetry
                 done:(CodaSourceDone)done {
    NSString *keyword = CodaCleanSearchText(title);
    NSString *first = CodaFirstArtist(CodaCleanSearchText(artist));
    if (first.length > 0) keyword = [keyword stringByAppendingFormat:@" %@", first];
    if (keyword.length == 0) { done(nil, nil); return; }
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://c.y.qq.com/soso/fcgi-bin/client_search_cp"];
    if (!comp) { done(nil, nil); return; }
    comp.queryItems = @[ [NSURLQueryItem queryItemWithName:@"w" value:keyword],
                         [NSURLQueryItem queryItemWithName:@"format" value:@"json"],
                         [NSURLQueryItem queryItemWithName:@"n" value:@"15"],
                         [NSURLQueryItem queryItemWithName:@"p" value:@"1"],
                         [NSURLQueryItem queryItemWithName:@"new_json" value:@"1"],
                         [NSURLQueryItem queryItemWithName:@"cr" value:@"1"],
                         [NSURLQueryItem queryItemWithName:@"catZhida" value:@"1"],
                         [NSURLQueryItem queryItemWithName:@"t" value:@"0"] ];
    if (!comp.URL) { done(nil, nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comp.URL];
    req.timeoutInterval = 8.0;
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"
        forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"https://y.qq.com/" forHTTPHeaderField:@"Referer"];
    __weak typeof(self) weakSelf = self;
    [[CodaSourceSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        CodaRunOnMain(^{
            CodaLyricCenter *center = weakSelf;
            if (!center) return;
            id json = CodaJSONFromLooseData(data);
            NSDictionary *dataDict = [json isKindOfClass:[NSDictionary class]] ? json[@"data"] : nil;
            NSDictionary *songDict = [dataDict isKindOfClass:[NSDictionary class]] ? dataDict[@"song"] : nil;
            NSArray *list = [songDict isKindOfClass:[NSDictionary class]] ? songDict[@"list"] : nil;
            if (![list isKindOfClass:[NSArray class]] || list.count == 0) {
                if (allowRetry && first.length > 0) {
                    [center qqSearchTitle:title artist:@"" duration:duration allowRetry:NO done:done];
                } else {
                    done(nil, nil);
                }
                return;
            }
            double tolerance = CodaDurationTolerance(duration);
            NSString *bestMid = nil;
            double bestScore = -1e9;
            for (id item in list) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *song = item;
                NSString *songName = [song[@"name"] isKindOfClass:[NSString class]] ? song[@"name"]
                                   : ([song[@"title"] isKindOfClass:[NSString class]] ? song[@"title"] : @"");
                NSInteger titleMatch = CodaTitleMatch(songName, title);
                if (titleMatch == 0) continue;
                double songDuration = [song[@"interval"] isKindOfClass:[NSNumber class]]
                    ? [song[@"interval"] doubleValue] : 0.0;
                double diff = (songDuration > 1.0 && duration > 1.0) ? fabs(songDuration - duration) : -1.0;
                if (diff >= 0 && diff > tolerance) continue;
                NSMutableArray<NSString *> *artistKeys = [NSMutableArray array];
                NSArray *singers = [song[@"singer"] isKindOfClass:[NSArray class]] ? song[@"singer"] : @[];
                for (id s in singers) {
                    if ([s isKindOfClass:[NSDictionary class]] && [s[@"name"] isKindOfClass:[NSString class]]) {
                        [artistKeys addObjectsFromArray:CodaArtistKeys(s[@"name"])];
                    }
                }
                BOOL artistOK = CodaArtistMatch(artistKeys, artist);
                double score = 40.0 + (titleMatch == 1 ? 4.0 : 0.0) + (artistOK ? 30.0 : 0.0);
                if (diff >= 0) score += (tolerance - diff) * 2.0;
                NSString *mid = [song[@"mid"] isKindOfClass:[NSString class]] ? song[@"mid"]
                              : ([song[@"songmid"] isKindOfClass:[NSString class]] ? song[@"songmid"] : nil);
                if (mid.length > 0 && score > bestScore) {
                    bestScore = score;
                    bestMid = mid;
                }
            }
            if (bestMid.length == 0) {
                if (allowRetry && first.length > 0) {
                    [center qqSearchTitle:title artist:@"" duration:duration allowRetry:NO done:done];
                } else {
                    done(nil, nil);
                }
                return;
            }
            [center qqLyricMid:bestMid title:title done:done];
        });
    }] resume];
}

- (void)qqLyricMid:(NSString *)mid title:(NSString *)title done:(CodaSourceDone)done {
    if (mid.length == 0) { done(nil, nil); return; }
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg"];
    if (!comp) { done(nil, nil); return; }
    comp.queryItems = @[ [NSURLQueryItem queryItemWithName:@"songmid" value:mid],
                         [NSURLQueryItem queryItemWithName:@"format" value:@"json"],
                         [NSURLQueryItem queryItemWithName:@"nobase64" value:@"0"],
                         [NSURLQueryItem queryItemWithName:@"g_tk" value:@"5381"],
                         [NSURLQueryItem queryItemWithName:@"loginUin" value:@"0"],
                         [NSURLQueryItem queryItemWithName:@"hostUin" value:@"0"],
                         [NSURLQueryItem queryItemWithName:@"platform" value:@"yqq"],
                         [NSURLQueryItem queryItemWithName:@"needNewCode" value:@"0"] ];
    if (!comp.URL) { done(nil, nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comp.URL];
    req.timeoutInterval = 8.0;
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"
        forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"https://y.qq.com/portal/player.html" forHTTPHeaderField:@"Referer"];
    [[CodaSourceSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        CodaRunOnMain(^{
            id json = CodaJSONFromLooseData(data);
            NSString *encoded = ([json isKindOfClass:[NSDictionary class]] && [json[@"lyric"] isKindOfClass:[NSString class]])
                ? json[@"lyric"] : nil;
            if (encoded.length == 0) { done(nil, nil); return; }
            NSData *raw = [[NSData alloc] initWithBase64EncodedString:encoded
                                                             options:NSDataBase64DecodingIgnoreUnknownCharacters];
            NSString *lrc = raw.length ? [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] : nil;
            NSArray<CodaLyricLine *> *lines = CodaParseLRC(CodaUnescapeHTML(lrc));
            if (lines.count < 3) { done(nil, nil); return; }
            done(lines, @"QQ 音乐");
        });
    }] resume];
}

/// 拿到的歌词统一入口：先入缓存，是当前这首才立刻生效。
- (void)adoptLines:(NSArray<CodaLyricLine *> *)lines title:(NSString *)title source:(NSString *)source {
    if (lines.count < 3 || title.length == 0) return;
    [self remember:lines title:title];
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    NSString *nowTitle = [info isKindOfClass:[NSDictionary class]] ? info[MPMediaItemPropertyTitle] : nil;
    if (![nowTitle isEqualToString:title]) return;
    self.lines = lines;
    self.linesTitle = title;
    self.currentIndex = -1;
    self.writtenLine = nil;
    self.sourceHost = source;
}

- (NSString *)statusText {
    if (!self.enabled) return @"已关闭";
    if (self.lines.count == 0) {
        return [NSString stringWithFormat:@"这首还没查到歌词 · 已存 %lu 首",
                (unsigned long)self.cache.count];
    }
    NSString *line = @"";
    if (self.currentIndex >= 0 && (NSUInteger)self.currentIndex < self.lines.count) {
        line = self.lines[(NSUInteger)self.currentIndex].text ?: @"";
    }
    return [NSString stringWithFormat:@"已加载 %lu 句（%@）\n第 %ld 句：%@",
            (unsigned long)self.lines.count, self.sourceHost ?: @"?",
            (long)(self.currentIndex + 1), line.length ? line : @"—"];
}

@end

#pragma mark - 歌词设置页（车载播放 →「歌词设置」）

@interface CodaPluginSettingsViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSString *> *sourceKeys;
@end

@implementation CodaPluginSettingsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (!self) return nil;
    self.title = @"歌词设置";
    _sourceKeys = [[[CodaLyricCenter shared] sourceOrder] mutableCopy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"CodaSwitchCell"];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"CodaStatusCell"];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"CodaSourceCell"];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"CodaOffsetCell"];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"CodaLineModeCell"];
    self.tableView.allowsSelectionDuringEditing = NO;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"排序"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleSorting:)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.sourceKeys = [[[CodaLyricCenter shared] sourceOrder] mutableCopy];
    [self.tableView reloadData];
}

- (void)dismissSettingsPage {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark 排序开关

- (void)toggleSorting:(UIBarButtonItem *)sender {
    BOOL editing = !self.tableView.isEditing;
    [self.tableView setEditing:editing animated:YES];
    sender.title = editing ? @"完成" : @"排序";
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 2;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;      // 只要拖动，不要删除的红杠
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 2;
}

- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath
           toIndexPath:(NSIndexPath *)destinationIndexPath {
    if (sourceIndexPath.section != 2 || destinationIndexPath.section != 2) return;
    if ((NSUInteger)sourceIndexPath.row >= self.sourceKeys.count) return;
    NSString *key = self.sourceKeys[(NSUInteger)sourceIndexPath.row];
    [self.sourceKeys removeObjectAtIndex:(NSUInteger)sourceIndexPath.row];
    NSUInteger dest = MIN((NSUInteger)destinationIndexPath.row, self.sourceKeys.count);
    [self.sourceKeys insertObject:key atIndex:dest];
    [[CodaLyricCenter shared] setSourceOrder:self.sourceKeys];
    [self.tableView reloadData];
}

/// 不许把来源拖到上面那一段里。
- (NSIndexPath *)tableView:(UITableView *)tableView
    targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath
                         toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    if (proposedDestinationIndexPath.section != 2) {
        NSInteger last = MAX(0, (NSInteger)self.sourceKeys.count - 1);
        return [NSIndexPath indexPathForRow:last inSection:2];
    }
    return proposedDestinationIndexPath;
}

#pragma mark 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    if (section == 1) return 2;      // 歌词位置：歌名行 / 副标题行
    if (section == 3) return 4;      // 当前偏移 / 快一点 / 慢一点 / 还原
    return (NSInteger)self.sourceKeys.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"锁屏歌词";
    if (section == 1) return @"歌词显示在";
    if (section == 3) return @"歌词快慢（每次 0.5 秒）";
    return @"歌词来源（从上往下依次查询）";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"打开后，锁屏“正在播放”卡片上会出现正在唱的这一句。"
               @"关掉开关会立刻把 App 原来的文字还原。";
    }
    if (section == 1) {
        return @"歌名行：歌词写在歌名那行（最大那行），副标题显示“歌名 — 歌手名”。"
               @"副标题行：歌词写在副标题那行，歌名保持原样。改完立刻生效。";
    }
    if (section == 3) {
        return @"歌词比人声先出来（抢拍）就点「慢一点」，比人声后出来（跟不上）就点「快一点」。"
               @"点一下改 0.5 秒，改完立刻生效；「还原」把偏移清零。";
    }
    return @"点右上角「排序」可以拖动调整先后；第一个源没查到就自动换下一个。"
           @"关掉的源不参与查询；全关掉就查不到歌词了。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0 && indexPath.row == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CodaSwitchCell"
                                                               forIndexPath:indexPath];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"锁屏显示歌词";
        cell.textLabel.numberOfLines = 1;
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.textLabel.textColor = [UIColor labelColor];
        UISwitch *sw = (UISwitch *)cell.accessoryView;
        if (!sw || ![sw isKindOfClass:[UISwitch class]]) {
            sw = [[UISwitch alloc] init];
            [sw addTarget:self action:@selector(lyricSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        }
        sw.on = [CodaLyricCenter shared].switchOn;
        return cell;
    }
    if (indexPath.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CodaStatusCell"
                                                               forIndexPath:indexPath];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.numberOfLines = 0;
        cell.textLabel.font = [UIFont systemFontOfSize:14];
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.textLabel.text = [NSString stringWithFormat:@"歌词状态：%@", [[CodaLyricCenter shared] statusText]];
        return cell;
    }

    if (indexPath.section == 1) {
        // 歌词显示在哪一行：歌名行（默认）/ 副标题行。
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CodaLineModeCell"
                                                               forIndexPath:indexPath];
        BOOL titleMode = [[CodaLyricCenter shared] isTitleLineMode];
        BOOL selected = (indexPath.row == 0) ? titleMode : !titleMode;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.textLabel.text = (indexPath.row == 0) ? @"歌名行（默认）" : @"副标题行";
        cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark
                                      : UITableViewCellAccessoryNone;
        return cell;
    }
    if (indexPath.section == 3) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CodaOffsetCell"
                                                               forIndexPath:indexPath];
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        switch (indexPath.row) {
            case 0:
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                cell.textLabel.text = [NSString stringWithFormat:@"当前偏移：%@",
                                       [[CodaLyricCenter shared] lyricOffsetText]];
                cell.textLabel.textColor = [UIColor secondaryLabelColor];
                cell.textLabel.font = [UIFont systemFontOfSize:15];
                break;
            case 1:
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                cell.textLabel.text = @"快一点（提前 0.5 秒）";
                break;
            case 2:
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                cell.textLabel.text = @"慢一点（延后 0.5 秒）";
                break;
            default:
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                cell.textLabel.text = @"还原（偏移清零）";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                break;
        }
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CodaSourceCell"
                                                           forIndexPath:indexPath];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSString *key = self.sourceKeys[(NSUInteger)indexPath.row];
    cell.textLabel.text = CodaSourceDisplayName(key);
    cell.textLabel.font = [UIFont systemFontOfSize:17];
    cell.textLabel.textColor = [UIColor labelColor];

    UISwitch *sw = (UISwitch *)cell.accessoryView;
    if (!sw || ![sw isKindOfClass:[UISwitch class]]) {
        sw = [[UISwitch alloc] init];
        [sw addTarget:self action:@selector(sourceSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    }
    sw.restorationIdentifier = key;            // 用这个记住自己属于哪个源
    sw.on = [[CodaLyricCenter shared] isSourceEnabled:key];
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0 && indexPath.row == 1) return UITableViewAutomaticDimension;
    return 48;
}

- (CGFloat)tableView:(UITableView *)tableView estimatedHeightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 56;
}

#pragma mark 点击「快/慢/还原」

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        // 切歌词位置：点完立刻生效。
        [[CodaLyricCenter shared] setLyricLineMode:(indexPath.row == 0 ? @"title" : @"artist")];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1]
                      withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    if (indexPath.section != 3) return;
    CodaLyricCenter *center = [CodaLyricCenter shared];
    if (indexPath.row == 1) {
        [center adjustLyricOffsetBy:-0.5];
    } else if (indexPath.row == 2) {
        [center adjustLyricOffsetBy:0.5];
    } else if (indexPath.row == 3) {
        [center resetLyricOffset];
    } else {
        return;
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                  withRowAnimation:UITableViewRowAnimationNone];
}

- (void)lyricSwitchChanged:(UISwitch *)sender {
    [[CodaLyricCenter shared] setSwitchOn:sender.isOn];
    [self.tableView reloadData];
}

- (void)sourceSwitchChanged:(UISwitch *)sender {
    NSString *key = sender.restorationIdentifier;
    if (key.length == 0) return;
    [[CodaLyricCenter shared] setSource:key enabled:sender.isOn];
    // 全关掉就没得查了，提醒一句。
    if ([[CodaLyricCenter shared] activeSources].count == 0) {
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:@"所有来源都关掉了"
                                                message:@"至少留一个，否则查不到歌词。"
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

@end

#pragma mark - 设置页入口（「车载播放」按钮）

/// Coda 的设置页是 SwiftUI 写的，dylib 插不进它的一行列表，
/// 所以入口做成设置页左上角的一个按钮 —— 点进去是上面那个页面。
/// 找页面的办法：标题含“设置”、或页面里出现设置页独有的行（账号 / 通用 /
/// 退出登录 / 清除缓存 …）。找不到控制器就在可见的导航栏上直接贴一个按钮。
@interface CodaSettingsEntry : NSObject
+ (instancetype)shared;
- (void)start;
- (void)refresh;
@end

@implementation CodaSettingsEntry {
    NSTimer *_poll;
    BOOL _opening;
}

+ (instancetype)shared {
    static CodaSettingsEntry *entry = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ entry = [[CodaSettingsEntry alloc] init]; });
    return entry;
}

- (void)start {
    [self installAppearSwizzle];
    if (_poll) return;
    __weak typeof(self) weakSelf = self;
    _poll = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf refresh];
    }];
}

- (void)refresh {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
        return;
    }
    UIViewController *settingsVC = [self findSettingsViewController];
    if (settingsVC) {
        UINavigationItem *navItem = settingsVC.navigationItem;
        BOOL hasButton = NO;
        for (UIBarButtonItem *item in navItem.leftBarButtonItems) {
            if ([item.title isEqualToString:@"车载播放"]) { hasButton = YES; break; }
        }
        if (!hasButton) {
            UIBarButtonItem *entry =
                [[UIBarButtonItem alloc] initWithTitle:@"车载播放"
                                                 style:UIBarButtonItemStylePlain
                                                target:self
                                                action:@selector(entryTapped:)];
            NSMutableArray<UIBarButtonItem *> *left =
                [navItem.leftBarButtonItems mutableCopy] ?: [NSMutableArray array];
            [left addObject:entry];
            navItem.leftBarButtonItems = left;
        }
        UINavigationBar *bar = settingsVC.navigationController.navigationBar;
        if (bar) {
            for (UIView *sub in [bar.subviews copy]) {
                if (sub.tag == 9001) [sub removeFromSuperview];
            }
        }
        return;
    }
    // 找不到控制器：退而在可见的“设置”导航栏左上角贴一个按钮。
    UINavigationBar *bar = [self findSettingsNavBar];
    if (!bar) {
        [self removeStrayButtons];
        return;
    }
    if (bar.backItem) {                       // 已经进到子页面，别盖住返回箭头
        for (UIView *sub in [bar.subviews copy]) {
            if (sub.tag == 9001) [sub removeFromSuperview];
        }
        return;
    }
    [self addSubviewButtonToBar:bar];
}

#pragma mark 找设置页

- (UIViewController *)findSettingsViewController {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (!window.rootViewController) continue;
        UIViewController *found = [self findSettingsIn:window.rootViewController depth:0];
        if (found) return found;
    }
    return nil;
}

- (UIViewController *)findSettingsIn:(UIViewController *)vc depth:(NSInteger)depth {
    if (!vc || depth > 10) return nil;
    if ([self isSettingsPage:vc]) return vc;
    if (vc.presentedViewController) {
        UIViewController *found = [self findSettingsIn:vc.presentedViewController depth:depth + 1];
        if (found) return found;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = [self findSettingsIn:child depth:depth + 1];
        if (found) return found;
    }
    return nil;
}


- (BOOL)isSettingsPage:(UIViewController *)vc {
    if (!vc) return NO;
    if ([vc isKindOfClass:[CodaPluginSettingsViewController class]]) return NO;
    // 插件自己的两个页面不算“设置页”，否则会在自己的页面上再贴一个入口按钮。
    if ([NSStringFromClass([vc class]) isEqualToString:@"CAPSettingsViewController"]) return NO;
    if ([vc isKindOfClass:[UINavigationController class]]) return NO;
    NSString *navTitle = vc.navigationItem.title;
    if (navTitle && [navTitle containsString:@"设置"]) return YES;
    NSString *title = vc.title;
    if (title && [title containsString:@"设置"]) return YES;
    NSString *barTitle = vc.navigationController.navigationBar.topItem.title;
    if (barTitle && [barTitle containsString:@"设置"]) return YES;
    UIView *view = vc.view;
    if (view && view.window) {
        NSUInteger remaining = 5000;
        if ([self subtreeHasSettingsRow:view remaining:&remaining]) return YES;
    }
    return NO;
}

/// 设置页独有的行文字（只看 UILabel / UIButton / 无障碍标签）
- (BOOL)viewLooksLikeSettingsRow:(UIView *)view {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"账号", @"通用", @"退出登录", @"清除缓存", @"隐私",
                     @"检查更新", @"音乐账号", @"自动混音", @"自定义源",
                     @"存储空间", @"同步设置", @"开源"];
    });
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    if ([view isKindOfClass:[UILabel class]] && ((UILabel *)view).text.length > 0) {
        [texts addObject:((UILabel *)view).text];
    }
    if ([view isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)view) titleForState:UIControlStateNormal];
        if (t.length > 0) [texts addObject:t];
    }
    if (view.accessibilityLabel.length > 0) [texts addObject:view.accessibilityLabel];
    for (NSString *t in texts) {
        for (NSString *keyword in keywords) {
            if ([t containsString:keyword]) return YES;
        }
    }
    return NO;
}

- (BOOL)subtreeHasSettingsRow:(UIView *)view remaining:(NSUInteger *)remaining {
    if (!view || *remaining == 0) return NO;
    (*remaining)--;
    if ([self viewLooksLikeSettingsRow:view]) return YES;
    for (UIView *sub in view.subviews) {
        if ([self subtreeHasSettingsRow:sub remaining:remaining]) return YES;
        if (*remaining == 0) return NO;
    }
    return NO;
}

#pragma mark 导航栏兜底

- (UINavigationBar *)findSettingsNavBar {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (!window.rootViewController) continue;
        NSUInteger remaining = 5000;
        if (![self subtreeHasSettingsRow:window remaining:&remaining]) continue;
        NSUInteger barBudget = 5000;
        UINavigationBar *bar = [self frontmostBarIn:window remaining:&barBudget];
        if (bar) return bar;
    }
    return nil;
}

- (UINavigationBar *)frontmostBarIn:(UIView *)view remaining:(NSUInteger *)remaining {
    if (!view || *remaining == 0) return nil;
    (*remaining)--;
    UINavigationBar *found = nil;
    if ([view isKindOfClass:[UINavigationBar class]]) {
        UINavigationBar *bar = (UINavigationBar *)view;
        if (bar.window && !bar.hidden && bar.alpha > 0.01) found = bar;
    }
    for (UIView *sub in view.subviews) {
        UINavigationBar *deeper = [self frontmostBarIn:sub remaining:remaining];
        if (deeper) found = deeper;
        if (*remaining == 0) return found;
    }
    return found;
}

- (void)addSubviewButtonToBar:(UINavigationBar *)bar {
    if (!bar) return;
    for (UIView *sub in bar.subviews) {          // 已经有了
        if (sub.tag == 9001) return;
    }
    for (UIBarButtonItem *item in bar.topItem.leftBarButtonItems) {
        if ([item.title isEqualToString:@"车载播放"]) return;
    }
    UIButton *entry = [UIButton buttonWithType:UIButtonTypeSystem];
    entry.tag = 9001;
    [entry setTitle:@"车载播放" forState:UIControlStateNormal];
    entry.titleLabel.font = [UIFont systemFontOfSize:17];
    [entry addTarget:self action:@selector(entryTapped:) forControlEvents:UIControlEventTouchUpInside];
    [entry sizeToFit];
    CGRect frame = entry.frame;
    CGFloat barHeight = MIN(bar.bounds.size.height, 44.0);
    frame.origin.x = 12;
    frame.origin.y = (barHeight - frame.size.height) / 2.0;
    if (frame.origin.y < 0) frame.origin.y = 0;
    frame.size.width += 12;
    entry.frame = frame;
    entry.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    [bar addSubview:entry];
}

- (void)removeStrayButtons {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        [self removeButtonsIn:window];
    }
}

- (void)removeButtonsIn:(UIView *)view {
    if (!view) return;
    if ([view isKindOfClass:[UINavigationBar class]]) {
        for (UIView *sub in [view.subviews copy]) {
            if (sub.tag == 9001) [sub removeFromSuperview];
        }
    }
    for (UIView *sub in view.subviews) [self removeButtonsIn:sub];
}

#pragma mark 打开插件页

- (void)entryTapped:(id)sender {
    if (_opening) return;
    _opening = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_opening = NO;
    });

    // 插件以「车载播放」为主页：入口直接进车载播放，歌词设置是它的子页。
    UIViewController *root = nil;
    Class carClass = NSClassFromString(@"CAPSettingsViewController");
    if (carClass) {
        root = [[carClass alloc] init];
    } else {
        root = [[CodaPluginSettingsViewController alloc] init];
    }

    UIViewController *settingsVC = [self findSettingsViewController];
    if (settingsVC && settingsVC.navigationController) {
        [settingsVC.navigationController pushViewController:root animated:YES];
        return;
    }
    // 没有导航栈：弹一个自己的导航控制器
    if (![root isKindOfClass:[CodaPluginSettingsViewController class]]) {
        // 车载页自己有 dismiss 能力，这里给它配一个「完成」
        SEL dismissSel = NSSelectorFromString(@"dismissSelf");
        if ([root respondsToSelector:dismissSel]) {
            root.navigationItem.leftBarButtonItem =
                [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                             target:root
                                                             action:dismissSel];
        }
    } else {
        CodaPluginSettingsViewController *page = (CodaPluginSettingsViewController *)root;
        page.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                         target:page
                                                         action:@selector(dismissSettingsPage)];
    }
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    UIViewController *top = settingsVC;
    if (!top) {
        UIWindow *key = [UIApplication sharedApplication].keyWindow;
        top = key.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
    }
    if (top) [top presentViewController:nav animated:YES completion:nil];
}

#pragma mark 页面出现时立刻补按钮

- (void)installAppearSwizzle {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [UIViewController class];
        Method orig = class_getInstanceMethod(cls, @selector(viewDidAppear:));
        Method mine = class_getInstanceMethod(cls, @selector(codaLite_viewDidAppear:));
        if (orig && mine) method_exchangeImplementations(orig, mine);
    });
}

@end

@interface UIViewController (CodaLiteAppear)
- (void)codaLite_viewDidAppear:(BOOL)animated;
@end

@implementation UIViewController (CodaLiteAppear)

- (void)codaLite_viewDidAppear:(BOOL)animated {
    // 交换之后这个选择器指向的就是系统原来的实现，不会递归。
    [self codaLite_viewDidAppear:animated];
    [[CodaSettingsEntry shared] refresh];
}

@end

#pragma mark - 入口

static BOOL CodaIsTargetApp(void) {
    NSString *exe = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleExecutable"];
    if ([exe isEqualToString:kCodaExecutableName]) return YES;
    return [NSProcessInfo.processInfo.processName isEqualToString:kCodaExecutableName];
}

__attribute__((constructor)) static void CodaLyricInit(void) {
    @autoreleasepool {
        if (!CodaIsTargetApp()) return;
        [[CodaLyricCenter shared] install];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[CodaSettingsEntry shared] start];
        });
    }
}
