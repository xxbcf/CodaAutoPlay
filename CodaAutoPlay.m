//
//  CodaAutoPlay.m
//  CodaAutoPlay — 让 Coda 在车载蓝牙 / CarPlay 接入时自动继续上次播放。
//
//  入口：Coda 设置页左上角「车载播放」按钮。
//  设置项存在 NSUserDefaults 里，改完立刻生效，不用重装。
//
//  设计原则：播放侧只用 Apple 的稳定接口（AVAudioSession 路由通知 + MediaRemote 播放指令），
//  不依赖 Coda 内部的任何 Swift 类或符号；入口只往设置页的 UINavigationItem 上挂按钮，
//  不碰它的 SwiftUI 列表结构。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <unistd.h>
#import <stdarg.h>

static NSString *const kCodaExecutableName = @"CodaIOS";

static NSString *const kKeyCarPlay      = @"CodaAutoPlay.autoPlayCarPlay";
static NSString *const kKeyBluetooth    = @"CodaAutoPlay.autoPlayBluetooth";
static NSString *const kKeyAnyDevice    = @"CodaAutoPlay.bluetoothAnyDevice";
static NSString *const kKeyWhitelist    = @"CodaAutoPlay.bluetoothWhitelist";
static NSString *const kKeyKeepAlive    = @"CodaAutoPlay.keepAlive";
static NSString *const kKeySettleDelay  = @"CodaAutoPlay.settleDelay";
static NSString *const kKeyCooldown     = @"CodaAutoPlay.cooldown";

// 「打开 App 时自动播放」两个独立开关：一个只认车机/蓝牙，一个任何输出都播。
static NSString *const kKeyStartupCarBT = @"CodaAutoPlay.startupAutoPlayCarOrBT";
static NSString *const kKeyStartupAny   = @"CodaAutoPlay.startupAutoPlayAny";

// 保活时长（分钟，0 = 不限制），默认 60
static NSString *const kKeyKeepAliveMinutes = @"CodaAutoPlay.keepAliveMinutes";

static const NSInteger kKeepAliveDefaultMinutes = 60;

static NSInteger CAPKeepAliveMinutes(void) {
    NSNumber *stored = [[NSUserDefaults standardUserDefaults] objectForKey:kKeyKeepAliveMinutes];
    if (!stored) { return kKeepAliveDefaultMinutes; }
    return stored.integerValue;
}

static NSString *CAPKeepAliveMinutesLabel(NSInteger minutes) {
    if (minutes <= 0) { return @"不限制"; }
    if (minutes % 60 == 0) {
        return [NSString stringWithFormat:@"%ld 小时", (long)(minutes / 60)];
    }
    return [NSString stringWithFormat:@"%ld 分钟", (long)minutes];
}

static NSString *const kLogFileName = @"CodaAutoPlay.log";

#ifndef CAP_VERSION
#define CAP_VERSION "dev"
#endif

// 兜底贴在导航栏上的按钮 tag（导航栏 item 找不到时才用）
static const NSInteger kSettingsEntryButtonTag = 9101;

#pragma mark - 日志

static NSString *CAPDocumentsPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        path = dirs.firstObject ?: NSTemporaryDirectory();
    });
    return path;
}

static void CAPLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[CodaAutoPlay] %@", message);

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"%@  %@\n", [formatter stringFromDate:[NSDate date]], message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) { return; }

    NSString *path = [CAPDocumentsPath() stringByAppendingPathComponent:kLogFileName];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if (attrs && [attrs fileSize] > 200 * 1024) {
        [fm removeItemAtPath:path error:nil];
    }
    if (![fm fileExistsAtPath:path]) {
        [data writeToFile:path atomically:YES];
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) { return; }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    } @finally {
        [handle closeFile];
    }
}

#pragma mark - 配置（NSUserDefaults，设置页直接写）

static BOOL CAPBoolValue(NSString *key, BOOL fallback) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return value ? [value boolValue] : fallback;
}

static double CAPDoubleValue(NSString *key, double fallback) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return value ? [value doubleValue] : fallback;
}

static NSArray<NSString *> *CAPWhitelist(void) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:kKeyWhitelist];
    if (![value isKindOfClass:[NSArray class]]) { return @[]; }
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (id item in (NSArray *)value) {
        if ([item isKindOfClass:[NSString class]] && [item length]) {
            [list addObject:item];
        }
    }
    return list;
}

static void CAPSetWhitelist(NSArray<NSString *> *list) {
    [[NSUserDefaults standardUserDefaults] setObject:(list ?: @[]) forKey:kKeyWhitelist];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

@interface CAPConfig : NSObject
@property (nonatomic) BOOL autoPlayCarPlay;
@property (nonatomic) BOOL autoPlayBluetooth;
@property (nonatomic) BOOL anyBluetoothDevice;
@property (nonatomic) BOOL keepAlive;
@property (nonatomic) NSTimeInterval settleDelay;
@property (nonatomic) NSTimeInterval cooldown;
@property (nonatomic, copy) NSArray<NSString *> *whitelist;
@end

@implementation CAPConfig
@end

static CAPConfig *CAPLoadConfig(void) {
    CAPConfig *config = [[CAPConfig alloc] init];
    config.autoPlayCarPlay   = CAPBoolValue(kKeyCarPlay, YES);
    config.autoPlayBluetooth = CAPBoolValue(kKeyBluetooth, YES);
    config.anyBluetoothDevice = CAPBoolValue(kKeyAnyDevice, YES);
    config.keepAlive = CAPBoolValue(kKeyKeepAlive, YES);
    config.settleDelay = CAPDoubleValue(kKeySettleDelay, 1.5);
    config.cooldown    = CAPDoubleValue(kKeyCooldown, 30.0);
    config.whitelist   = CAPWhitelist();
    if (config.settleDelay < 0.2) { config.settleDelay = 0.2; }
    if (config.cooldown < 0.0) { config.cooldown = 0.0; }
    return config;
}

static BOOL CAPBluetoothAllowed(CAPConfig *config, NSString *portName) {
    if (config.anyBluetoothDevice) { return YES; }
    if (!portName.length) { return NO; }
    for (NSString *name in config.whitelist) {
        if ([portName.lowercaseString containsString:name.lowercaseString]) { return YES; }
    }
    return NO;
}

static NSString *CAPRouteKindLabel(AVAudioSessionPortDescription *output) {
    if (!output) { return @"无输出"; }
    if ([output.portType isEqualToString:AVAudioSessionPortCarAudio]) { return @"CarPlay"; }
    if ([output.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [output.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [output.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
        return @"蓝牙";
    }
    if ([output.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker]) { return @"扬声器"; }
    if ([output.portType isEqualToString:AVAudioSessionPortHeadphones]) { return @"耳机"; }
    return output.portType;
}

static NSString *CAPCurrentOutputDescription(void) {
    AVAudioSessionPortDescription *output = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if (!output) { return @"当前没有音频输出"; }
    return [NSString stringWithFormat:@"%@ · %@", output.portName ?: @"未知设备", CAPRouteKindLabel(output)];
}

#pragma mark - MediaRemote

typedef void (^CAPPIDHandler)(int pid);
typedef void (^CAPPlayingHandler)(Boolean playing);

typedef void (*CAPGetPIDFn)(dispatch_queue_t queue, CAPPIDHandler handler);
typedef void (*CAPGetPlayingFn)(dispatch_queue_t queue, CAPPlayingHandler handler);
typedef Boolean (*CAPSendCommandFn)(unsigned int command, CFDictionaryRef options);
typedef void (*CAPSetCanBeNowPlayingFn)(Boolean canBeNowPlaying);

// MediaRemote 的 kMRPlay 就是 0，这里不引入私有头文件。
static const unsigned int CAPCommandPlay = 0;

static void CAPShowAlert(NSString *title, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *keyWindow = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) { continue; }
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) { keyWindow = window; break; }
            }
            if (keyWindow) { break; }
        }
        UIViewController *presenter = keyWindow.rootViewController;
        if (!presenter) { return; }
        while (presenter.presentedViewController) { presenter = presenter.presentedViewController; }

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                      message:message
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [alert dismissViewControllerAnimated:YES completion:nil];
        });
    });
}

static void CAPFirePlayback(NSString *reasonText) {
    void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (!handle) {
        CAPLog(@"拉不起 MediaRemote，放弃本次触发");
        return;
    }

    CAPGetPIDFn getPID = (CAPGetPIDFn)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationPID");
    CAPGetPlayingFn getPlaying = (CAPGetPlayingFn)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    CAPSendCommandFn sendCommand = (CAPSendCommandFn)dlsym(handle, "MRMediaRemoteSendCommand");
    CAPSetCanBeNowPlayingFn setCanBeNowPlaying = (CAPSetCanBeNowPlayingFn)dlsym(handle, "MRMediaRemoteSetCanBeNowPlayingApplication");

    if (!sendCommand) {
        CAPLog(@"没有 MRMediaRemoteSendCommand，系统版本可能已改动");
        return;
    }

    void (^sendPlay)(void) = ^{
        Boolean ok = sendCommand(CAPCommandPlay, NULL);
        CAPLog(@"已发送播放指令（%@），返回值 %d", reasonText, (int)ok);
    };

    void (^wakeAndPlay)(void) = ^{
        if (setCanBeNowPlaying) {
            setCanBeNowPlaying(true);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), sendPlay);
        } else {
            sendPlay();
        }
    };

    if (!getPID) {
        CAPLog(@"无法查询 Now Playing 归属，直接发送播放指令");
        sendPlay();
        return;
    }

    dispatch_queue_t queue = dispatch_get_main_queue();
    getPID(queue, ^(int pid) {
        if (pid == (int)getpid()) {
            CAPLog(@"%@：Coda 已是 Now Playing，继续上次播放", reasonText);
            sendPlay();
            return;
        }
        if (!getPlaying) {
            CAPLog(@"Now Playing 是别的 App，先接管再播放");
            wakeAndPlay();
            return;
        }
        getPlaying(queue, ^(Boolean playing) {
            if (playing) {
                CAPLog(@"别的 App 正在播放，不打断（%@）", reasonText);
                return;
            }
            wakeAndPlay();
        });
    });
}

#pragma mark - 后台保活

// 锁屏后 Coda 一旦暂停，音频会话释放，进程就被系统挂起 —— 这时蓝牙重连的路由通知
// 根本送不到进程里，自然也就不会自动播放。所以进后台时放一段听不见的静音循环，
// 让进程一直活着；触发播放成功、或回到前台、或超时就关掉。

static AVAudioPlayer *gKeepAlivePlayer = nil;
static UIBackgroundTaskIdentifier gKeepAliveTask = 0;   // 0 == UIBackgroundTaskInvalid，但不能用常量初始化
static BOOL gKeepAliveTaskActive = NO;
static NSTimer *gKeepAliveTimeout = nil;
static BOOL gKeepAliveWanted = NO;      // 我们希望保活活着（被中断打断后靠它恢复）

static NSData *CAPSilentWAVData(void) {
    // 8kHz / 单声道 / 16bit / 1 秒全零，够小，循环播放几乎不耗电。
    uint32_t sampleRate = 8000;
    uint32_t dataSize = sampleRate * 2;
    uint32_t riffSize = 36 + dataSize;
    uint32_t byteRate = sampleRate * 2;

    NSMutableData *data = [NSMutableData data];
    [data appendBytes:"RIFF" length:4];
    [data appendBytes:&riffSize length:4];
    [data appendBytes:"WAVEfmt " length:8];
    uint32_t chunkSize = 16;
    [data appendBytes:&chunkSize length:4];
    uint16_t format = 1;                        // PCM
    [data appendBytes:&format length:2];
    uint16_t channels = 1;
    [data appendBytes:&channels length:2];
    [data appendBytes:&sampleRate length:4];
    [data appendBytes:&byteRate length:4];
    uint16_t blockAlign = 2;
    [data appendBytes:&blockAlign length:2];
    uint16_t bitsPerSample = 16;
    [data appendBytes:&bitsPerSample length:2];
    [data appendBytes:"data" length:4];
    [data appendBytes:&dataSize length:4];
    [data appendData:[NSMutableData dataWithLength:dataSize]];
    return data;
}

static void CAPKeepAliveEndTask(void) {
    if (!gKeepAliveTaskActive) { return; }
    [[UIApplication sharedApplication] endBackgroundTask:gKeepAliveTask];
    gKeepAliveTask = 0;
    gKeepAliveTaskActive = NO;
}

static void CAPKeepAliveStop(NSString *reason) {
    gKeepAliveWanted = NO;
    if (gKeepAliveTimeout) {
        [gKeepAliveTimeout invalidate];
        gKeepAliveTimeout = nil;
    }
    BOOL wasPlaying = gKeepAlivePlayer.isPlaying;
    if (wasPlaying) { [gKeepAlivePlayer stop]; }
    CAPKeepAliveEndTask();
    if (wasPlaying) { CAPLog(@"后台保活关闭（%@）", reason); }
}

static void CAPKeepAliveStart(NSString *reason) {
    if (!CAPBoolValue(kKeyKeepAlive, YES)) { return; }
    // 已经在放（或者刚被中断、正在恢复）就不重复折腾。
    if (gKeepAliveWanted && gKeepAlivePlayer.isPlaying) { return; }
    gKeepAliveWanted = YES;

    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayback]) {
        [session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
                     options:AVAudioSessionCategoryOptionMixWithOthers
                       error:&error];
        if (error) { CAPLog(@"保活设置会话类别失败：%@", error.localizedDescription); }
    }
    error = nil;
    [session setActive:YES error:&error];
    if (error) { CAPLog(@"保活激活会话失败：%@", error.localizedDescription); }

    if (!gKeepAlivePlayer) {
        NSError *playerError = nil;
        gKeepAlivePlayer = [[AVAudioPlayer alloc] initWithData:CAPSilentWAVData() error:&playerError];
        if (!gKeepAlivePlayer) {
            CAPLog(@"保活初始化失败：%@", playerError.localizedDescription);
            return;
        }
        gKeepAlivePlayer.numberOfLoops = -1;
        gKeepAlivePlayer.volume = 0.0;
        [gKeepAlivePlayer prepareToPlay];
    }

    BOOL ok = [gKeepAlivePlayer play];
    CAPLog(@"后台保活开启（%@）：静音循环%@", reason, ok ? @"已启动" : @"启动失败");

    if (!gKeepAliveTaskActive) {
        gKeepAliveTask = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"CodaAutoPlay"
                                                                     expirationHandler:^{
            CAPLog(@"后台任务时间到，交还系统");
            CAPKeepAliveEndTask();
        }];
        gKeepAliveTaskActive = (gKeepAliveTask != UIBackgroundTaskInvalid);
    }

    if (gKeepAliveTimeout) { [gKeepAliveTimeout invalidate]; gKeepAliveTimeout = nil; }
    NSInteger minutes = CAPKeepAliveMinutes();
    if (minutes > 0) {
        gKeepAliveTimeout = [NSTimer scheduledTimerWithTimeInterval:(NSTimeInterval)minutes * 60.0
                                                            repeats:NO
                                                              block:^(NSTimer *timer) {
            CAPKeepAliveStop([NSString stringWithFormat:@"超过 %@", CAPKeepAliveMinutesLabel(minutes)]);
        }];
        CAPLog(@"保活时长：%@", CAPKeepAliveMinutesLabel(minutes));
    } else {
        CAPLog(@"保活时长：不限制");
    }
}

#pragma mark - 路由变化

// 一次“上车”只允许触发一次：无线 CarPlay 会先连蓝牙（HFP/A2DP）再切到 carAudio，
// 这两个通知都算同一次连接，用同一个 session 标记去重。
static BOOL gSessionConsumed = NO;
static NSUInteger gGeneration = 0;
static NSTimeInterval gLastFireTime = 0;

static void CAPHandleRouteChange(NSDictionary *userInfo) {
    NSNumber *reasonNumber = userInfo[AVAudioSessionRouteChangeReasonKey];
    if (!reasonNumber) { return; }
    AVAudioSessionRouteChangeReason reason = (AVAudioSessionRouteChangeReason)reasonNumber.unsignedIntegerValue;

    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
        CAPLog(@"输出设备断开，重置本次会话状态");
        gSessionConsumed = NO;
        gGeneration++;
        // 断开这一刻先把保活拉起来，否则 Coda 一暂停、会话一释放，进程就被挂起，
        // 后面重连的通知就再也收不到了。
        CAPKeepAliveStart(@"设备断开，等待重连");
        return;
    }

    if (reason != AVAudioSessionRouteChangeReasonNewDeviceAvailable) {
        return;
    }

    AVAudioSessionPortDescription *output = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if (!output) { return; }

    CAPConfig *config = CAPLoadConfig();
    NSString *display = nil;

    if ([output.portType isEqualToString:AVAudioSessionPortCarAudio]) {
        if (!config.autoPlayCarPlay) {
            CAPLog(@"CarPlay 接入，但开关是关闭的");
            return;
        }
        display = @"CarPlay 已连接";
    } else if ([output.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
               [output.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
               [output.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
        if (!config.autoPlayBluetooth) {
            CAPLog(@"蓝牙接入（%@），但开关是关闭的", output.portName);
            return;
        }
        if (!CAPBluetoothAllowed(config, output.portName)) {
            CAPLog(@"蓝牙设备「%@」不在白名单里，跳过", output.portName);
            return;
        }
        display = [NSString stringWithFormat:@"车载蓝牙已连接（%@）", output.portName ?: @"未知设备"];
    } else {
        return;
    }

    if (gSessionConsumed) {
        CAPLog(@"%@：本次连接已经触发过，不重复执行", display);
        return;
    }
    gSessionConsumed = YES;

    gGeneration++;
    NSUInteger generation = gGeneration;
    NSTimeInterval delay = config.settleDelay;

    CAPLog(@"检测到 %@，%.1f 秒后尝试播放", display, delay);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != gGeneration) { return; }

        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - gLastFireTime < config.cooldown) {
            CAPLog(@"距离上次触发不足 %.0f 秒，跳过", config.cooldown);
            return;
        }
        gLastFireTime = now;
        CAPFirePlayback(display);
    });
}

#pragma mark - 插件设置页

@interface CAPSettingsViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSString *> *devices;
@end

// 歌词模块在另一个编译单元（CodaTweak.m）里，这里只声明用到的接口。
@interface CodaLyricCenter : NSObject
+ (instancetype)shared;
- (BOOL)switchOn;
- (void)setSwitchOn:(BOOL)on;
- (NSUInteger)cacheCount;
- (void)clearCache;
@end

static CodaLyricCenter *CAPLyricCenter(void) {
    if (!NSClassFromString(@"CodaLyricCenter")) { return nil; }
    return [CodaLyricCenter shared];
}

@implementation CAPSettingsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"车载播放";
        _devices = [CAPWhitelist() mutableCopy] ?: [NSMutableArray array];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = 48;
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"cell"];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)closeTapped:(id)sender {
    [self dismissViewControllerAnimated:YES completion:nil];
}

/// 作为根页面时用的「完成」按钮回调
- (void)dismissSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 4;                              // CarPlay / 蓝牙 / 后台保活 / 保活时长
        case 1: return 2;                              // 打开 App：车机蓝牙 / 任何输出
        case 2: return 3;                              // 车载歌词开关 / 歌词设置 / 清空缓存
        case 3: return 2;                              // 所有设备 / 仅白名单
        case 4: return self.devices.count + 2;         // 白名单 + 添加当前设备 + 手动添加
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"自动播放";
        case 1: return @"打开 App 时";
        case 2: return @"车载歌词";
        case 3: return @"蓝牙触发方式";
        case 4: return @"车机蓝牙白名单";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0:
            return @"接上车机后自动继续上次播放的那首歌和进度。Coda 需要还在运行，被系统彻底结束掉时无法唤起。\n\n「锁屏/后台保活」会在后台放一段听不见的静音，让进程不被系统冻结——关掉它，锁屏后断开蓝牙再连上大概率收不到通知，也就不会自动播放。代价是后台会一直有一点待机耗电（约 1%/小时）。\n\n「保活时长」到点后保险丝会断掉，进程可能被系统挂起。选「不限制」就一直挂着，适合每天长时间停放后直接上车；只是后台耗电会一直累积。";
        case 1:
            return @"这两个开关跟上面的「接入时自动播放」互不影响。\n· 车机/蓝牙：只有当前输出是 CarPlay 或蓝牙时才播，外放和耳机不播。\n· 任何情况：外放扬声器也照样播。\n两个都打开时以「任何情况」为准。都关掉时，打开 App 不会自动播，接上车机才播。";
        case 2:
            return @"打开后，锁屏“正在播放”卡片上会显示正在唱的这一句。「歌词设置」里可以调显示位置、来源、快慢；「清空歌词缓存」会把本地存下的歌词全部删掉，下次重新联网查。";
        case 3:
            return @"无线 CarPlay 会先连上车机蓝牙再切到 CarPlay，这两种接入只算一次，不会重复播放。选「仅白名单」时，只有名字匹配下面列表的蓝牙才会触发。";
        case 4:
            return [NSString stringWithFormat:@"匹配规则：包含即可，不区分大小写。\n当前输出：%@", CAPCurrentOutputDescription()];
        default:
            return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell" forIndexPath:indexPath];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = [UIColor labelColor];
    cell.detailTextLabel.text = nil;

    if (indexPath.section == 0) {
        if (indexPath.row == 3) {
            cell.textLabel.text = [NSString stringWithFormat:@"保活时长：%@",
                                   CAPKeepAliveMinutesLabel(CAPKeepAliveMinutes())];
            cell.textLabel.textColor = CAPBoolValue(kKeyKeepAlive, YES) ? [UIColor labelColor]
                                                                       : [UIColor secondaryLabelColor];
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row == 2) {
            cell.textLabel.text = @"锁屏/后台保活";
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = CAPBoolValue(kKeyKeepAlive, YES);
            toggle.tag = 102;
            [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        }
        BOOL isCarPlayRow = (indexPath.row == 0);
        cell.textLabel.text = isCarPlayRow ? @"CarPlay 接入时自动播放" : @"车载蓝牙接入时自动播放";
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.on = isCarPlayRow ? CAPBoolValue(kKeyCarPlay, YES) : CAPBoolValue(kKeyBluetooth, YES);
        toggle.tag = isCarPlayRow ? 100 : 101;
        [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }

    if (indexPath.section == 1) {
        BOOL anyRow = (indexPath.row == 1);
        cell.textLabel.text = anyRow ? @"任何情况下都自动播放" : @"车机 / 蓝牙上才自动播放";
        cell.textLabel.numberOfLines = 0;
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.on = anyRow ? CAPBoolValue(kKeyStartupAny, NO) : CAPBoolValue(kKeyStartupCarBT, NO);
        toggle.tag = anyRow ? 105 : 104;
        [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"车载歌词显示";
            UISwitch *toggle = [[UISwitch alloc] init];
            CodaLyricCenter *lyric = CAPLyricCenter();
            toggle.on = lyric ? lyric.switchOn : NO;
            toggle.enabled = (lyric != nil);
            toggle.tag = 103;
            [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        }
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (indexPath.row == 1) {
            cell.textLabel.text = @"歌词设置";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            NSUInteger count = CAPLyricCenter().cacheCount;
            cell.textLabel.text = count ? [NSString stringWithFormat:@"清空歌词缓存（%lu 首）", (unsigned long)count]
                                        : @"清空歌词缓存（暂无缓存）";
            cell.textLabel.textColor = [UIColor systemRedColor];
        }
        return cell;
    }

    if (indexPath.section == 3) {
        BOOL anyRow = (indexPath.row == 0);
        BOOL selected = anyRow ? CAPBoolValue(kKeyAnyDevice, YES) : !CAPBoolValue(kKeyAnyDevice, YES);
        cell.textLabel.text = anyRow ? @"所有蓝牙设备都播放" : @"仅白名单内的蓝牙";
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }

    if (indexPath.section == 4) {
        if (indexPath.row < (NSInteger)self.devices.count) {
            cell.textLabel.text = self.devices[indexPath.row];
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.textLabel.textColor = [UIColor labelColor];
            return cell;
        }
        NSInteger addIndex = indexPath.row - (NSInteger)self.devices.count;
        cell.textLabel.textColor = [UIColor systemBlueColor];
        if (addIndex == 0) {
            AVAudioSessionPortDescription *output = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
            NSString *name = output.portName;
            cell.textLabel.text = name.length ? [NSString stringWithFormat:@"添加当前设备：%@", name]
                                              : @"添加当前设备（现在没有连接设备）";
        } else {
            cell.textLabel.text = @"手动添加…";
        }
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    return cell;
}

- (void)toggleChanged:(UISwitch *)sender {
    if (sender.tag == 103) {
        CodaLyricCenter *lyric = CAPLyricCenter();
        [lyric setSwitchOn:sender.on];
        CAPLog(@"设置页：车载歌词显示 = %@", sender.on ? @"开" : @"关");
        return;
    }
    NSString *key = nil;
    switch (sender.tag) {
        case 100: key = kKeyCarPlay; break;
        case 101: key = kKeyBluetooth; break;
        case 102: key = kKeyKeepAlive; break;
        case 104: key = kKeyStartupCarBT; break;
        case 105: key = kKeyStartupAny; break;
        default: return;
    }
    [[NSUserDefaults standardUserDefaults] setBool:sender.on forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
    CAPLog(@"设置页：%@ = %@", key, sender.on ? @"开" : @"关");

    if (sender.tag == 102) {
        if (sender.on) {
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
                CAPKeepAliveStart(@"设置里刚打开");
            }
        } else {
            CAPKeepAliveStop(@"设置里关掉了");
        }
    }
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 4 && indexPath.row < (NSInteger)self.devices.count;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
                                            forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) { return; }
    [self.devices removeObjectAtIndex:indexPath.row];
    CAPSetWhitelist(self.devices);
    [tableView deleteRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0 && indexPath.row == 3) {
        [self chooseKeepAliveMinutes];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 1) {                       // 歌词设置
            Class lyricPage = NSClassFromString(@"CodaPluginSettingsViewController");
            if (!lyricPage) {
                CAPShowAlert(@"歌词模块不可用", @"这个 dylib 里没有带歌词模块。");
                return;
            }
            UIViewController *page = [[lyricPage alloc] init];
            if (self.navigationController) {
                [self.navigationController pushViewController:page animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:page];
                [self presentViewController:nav animated:YES completion:nil];
            }
            return;
        }
        if (indexPath.row == 2) {                       // 清空歌词缓存
            CodaLyricCenter *lyric = CAPLyricCenter();
            NSUInteger count = lyric.cacheCount;
            if (count == 0) {
                CAPShowAlert(@"没有缓存", @"现在本地没有存任何歌词。");
                return;
            }
            UIAlertController *alert =
                [UIAlertController alertControllerWithTitle:@"清空歌词缓存"
                                                    message:[NSString stringWithFormat:@"会删掉本地存的 %lu 首歌词，下次播放时重新联网查。", (unsigned long)count]
                                             preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            __weak typeof(self) weakSelf = self;
            [alert addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                [lyric clearCache];
                CAPLog(@"设置页：清空歌词缓存（%lu 首）", (unsigned long)count);
                [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                                  withRowAnimation:UITableViewRowAnimationNone];
            }]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        return;
    }

    if (indexPath.section == 3) {
        BOOL anyDevice = (indexPath.row == 0);
        [[NSUserDefaults standardUserDefaults] setBool:anyDevice forKey:kKeyAnyDevice];
        [[NSUserDefaults standardUserDefaults] synchronize];
        CAPLog(@"设置页：蓝牙触发方式 = %@", anyDevice ? @"所有设备" : @"仅白名单");
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:3]
                 withRowAnimation:UITableViewRowAnimationNone];
        return;
    }

    if (indexPath.section == 4) {
        if (indexPath.row < (NSInteger)self.devices.count) {
            return;
        }
        NSInteger addIndex = indexPath.row - (NSInteger)self.devices.count;
        if (addIndex == 0) {
            AVAudioSessionPortDescription *output = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
            NSString *name = output.portName;
            if (!name.length) {
                CAPShowAlert(@"现在没有连接的设备", @"先把车机蓝牙连上，再回来点这一行。");
                return;
            }
            [self addDeviceNamed:name];
        } else {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加白名单"
                                                                          message:@"输入车机蓝牙名称的片段，包含即匹配。"
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
                textField.placeholder = @"例如 BMW / Car / 大众";
                textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
            }];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            __weak typeof(self) weakSelf = self;
            [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                NSString *text = alert.textFields.firstObject.text;
                if (text.length) { [weakSelf addDeviceNamed:text]; }
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        }
    }
}

/// 保活时长：30 分钟 / 2 小时 / 8 小时 / 不限制
- (void)chooseKeepAliveMinutes {
    NSArray<NSNumber *> *options = @[@30, @120, @480, @0];
    NSInteger current = CAPKeepAliveMinutes();

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"锁屏/后台保活时长"
                                                                   message:@"到点后保活会自动停止，之后上车可能收不到重连通知。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *option in options) {
        NSInteger minutes = option.integerValue;
        NSString *title = CAPKeepAliveMinutesLabel(minutes);
        if (minutes == current) { title = [title stringByAppendingString:@"（当前）"]; }
        __weak typeof(self) weakSelf = self;
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) {
            [weakSelf applyKeepAliveMinutes:minutes];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    // iPad 上必须给锚点，否则会崩。
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                               CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)applyKeepAliveMinutes:(NSInteger)minutes {
    [[NSUserDefaults standardUserDefaults] setInteger:minutes forKey:kKeyKeepAliveMinutes];
    [[NSUserDefaults standardUserDefaults] synchronize];
    CAPLog(@"设置页：保活时长 = %@", CAPKeepAliveMinutesLabel(minutes));

    // 正在保活就按新时长重新计时
    if (CAPBoolValue(kKeyKeepAlive, YES) &&
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        CAPKeepAliveStop(@"改保活时长");
        CAPKeepAliveStart(@"改保活时长");
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                  withRowAnimation:UITableViewRowAnimationNone];
}

- (void)addDeviceNamed:(NSString *)name {
    for (NSString *existing in self.devices) {
        if ([existing caseInsensitiveCompare:name] == NSOrderedSame) {
            CAPShowAlert(@"已经在列表里了", name);
            return;
        }
    }
    [self.devices addObject:name];
    CAPSetWhitelist(self.devices);
    CAPLog(@"设置页：白名单新增 %@", name);
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:4]
                 withRowAnimation:UITableViewRowAnimationAutomatic];
}

@end

#pragma mark - 设置页入口

@interface CAPSettingsEntry : NSObject
+ (instancetype)shared;
- (void)start;
- (void)refresh;
@end

@implementation CAPSettingsEntry {
    NSTimer *_poll;
    BOOL _opening;
}

+ (instancetype)shared {
    static CAPSettingsEntry *entry = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ entry = [[CAPSettingsEntry alloc] init]; });
    return entry;
}

- (void)start {
    [self installAppearSwizzle];
    if (_poll) { return; }
    __weak typeof(self) weakSelf = self;
    _poll = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { return; }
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
            UIBarButtonItem *entry = [[UIBarButtonItem alloc] initWithTitle:@"车载播放"
                                                                    style:UIBarButtonItemStylePlain
                                                                   target:self
                                                                   action:@selector(entryTapped:)];
            NSMutableArray<UIBarButtonItem *> *left = [navItem.leftBarButtonItems mutableCopy] ?: [NSMutableArray array];
            [left addObject:entry];
            navItem.leftBarButtonItems = left;
        }
        UINavigationBar *bar = settingsVC.navigationController.navigationBar;
        if (bar) {
            for (UIView *sub in [bar.subviews copy]) {
                if (sub.tag == kSettingsEntryButtonTag) { [sub removeFromSuperview]; }
            }
        }
        return;
    }
    UINavigationBar *bar = [self findSettingsNavBar];
    if (!bar) {
        [self removeStrayButtons];
        return;
    }
    if (bar.backItem) {
        for (UIView *sub in [bar.subviews copy]) {
            if (sub.tag == kSettingsEntryButtonTag) { [sub removeFromSuperview]; }
        }
        return;
    }
    [self addSubviewButtonToBar:bar];
}

- (UIViewController *)findSettingsViewController {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (!window.rootViewController) { continue; }
        UIViewController *found = [self findSettingsIn:window.rootViewController depth:0];
        if (found) { return found; }
    }
    return nil;
}

- (UIViewController *)findSettingsIn:(UIViewController *)vc depth:(NSInteger)depth {
    if (!vc || depth > 10) { return nil; }
    if ([self isSettingsPage:vc]) { return vc; }
    if (vc.presentedViewController) {
        UIViewController *found = [self findSettingsIn:vc.presentedViewController depth:depth + 1];
        if (found) { return found; }
    }
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = [self findSettingsIn:child depth:depth + 1];
        if (found) { return found; }
    }
    return nil;
}

- (BOOL)isSettingsPage:(UIViewController *)vc {
    if (!vc) { return NO; }
    if ([vc isKindOfClass:[CAPSettingsViewController class]]) { return NO; }
    if ([vc isKindOfClass:[UINavigationController class]]) { return NO; }
    NSString *navTitle = vc.navigationItem.title;
    if (navTitle && [navTitle containsString:@"设置"]) { return YES; }
    NSString *title = vc.title;
    if (title && [title containsString:@"设置"]) { return YES; }
    NSString *barTitle = vc.navigationController.navigationBar.topItem.title;
    if (barTitle && [barTitle containsString:@"设置"]) { return YES; }
    UIView *view = vc.view;
    if (view && view.window) {
        NSUInteger remaining = 4000;
        if ([self subtreeHasSettingsRow:view remaining:&remaining]) { return YES; }
    }
    return NO;
}

- (BOOL)viewLooksLikeSettingsRow:(UIView *)view {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"账号", @"通用", @"退出登录", @"清除缓存", @"隐私",
                     @"检查更新", @"音乐账号", @"自定义源", @"存储空间", @"开源"];
    });
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    if ([view isKindOfClass:[UILabel class]] && ((UILabel *)view).text.length > 0) {
        [texts addObject:((UILabel *)view).text];
    }
    if ([view isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)view) titleForState:UIControlStateNormal];
        if (t.length > 0) { [texts addObject:t]; }
    }
    if (view.accessibilityLabel.length > 0) { [texts addObject:view.accessibilityLabel]; }
    for (NSString *text in texts) {
        for (NSString *keyword in keywords) {
            if ([text containsString:keyword]) { return YES; }
        }
    }
    return NO;
}

- (BOOL)subtreeHasSettingsRow:(UIView *)view remaining:(NSUInteger *)remaining {
    if (!view || *remaining == 0) { return NO; }
    (*remaining)--;
    if ([self viewLooksLikeSettingsRow:view]) { return YES; }
    for (UIView *sub in view.subviews) {
        if ([self subtreeHasSettingsRow:sub remaining:remaining]) { return YES; }
        if (*remaining == 0) { return NO; }
    }
    return NO;
}

- (UINavigationBar *)findSettingsNavBar {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (!window.rootViewController) { continue; }
        NSUInteger remaining = 4000;
        if (![self subtreeHasSettingsRow:window remaining:&remaining]) { continue; }
        NSUInteger budget = 4000;
        UINavigationBar *bar = [self frontmostBarIn:window remaining:&budget];
        if (bar) { return bar; }
    }
    return nil;
}

- (UINavigationBar *)frontmostBarIn:(UIView *)view remaining:(NSUInteger *)remaining {
    if (!view || *remaining == 0) { return nil; }
    (*remaining)--;
    UINavigationBar *found = nil;
    if ([view isKindOfClass:[UINavigationBar class]]) {
        UINavigationBar *bar = (UINavigationBar *)view;
        if (bar.window && !bar.hidden && bar.alpha > 0.01) { found = bar; }
    }
    for (UIView *sub in view.subviews) {
        UINavigationBar *deeper = [self frontmostBarIn:sub remaining:remaining];
        if (deeper) { found = deeper; }
        if (*remaining == 0) { return found; }
    }
    return found;
}

- (void)addSubviewButtonToBar:(UINavigationBar *)bar {
    if (!bar) { return; }
    for (UIView *sub in bar.subviews) {
        if (sub.tag == kSettingsEntryButtonTag) { return; }
    }
    for (UIBarButtonItem *item in bar.topItem.leftBarButtonItems) {
        if ([item.title isEqualToString:@"车载播放"]) { return; }
    }
    UIButton *entry = [UIButton buttonWithType:UIButtonTypeSystem];
    entry.tag = kSettingsEntryButtonTag;
    [entry setTitle:@"车载播放" forState:UIControlStateNormal];
    entry.titleLabel.font = [UIFont systemFontOfSize:17];
    [entry addTarget:self action:@selector(entryTapped:) forControlEvents:UIControlEventTouchUpInside];
    [entry sizeToFit];
    CGRect frame = entry.frame;
    CGFloat barHeight = MIN(bar.bounds.size.height, 44.0);
    frame.origin.x = 12;
    frame.origin.y = (barHeight - frame.size.height) / 2.0;
    if (frame.origin.y < 0) { frame.origin.y = 0; }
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
    if (!view) { return; }
    if ([view isKindOfClass:[UINavigationBar class]]) {
        for (UIView *sub in [view.subviews copy]) {
            if (sub.tag == kSettingsEntryButtonTag) { [sub removeFromSuperview]; }
        }
    }
    for (UIView *sub in view.subviews) { [self removeButtonsIn:sub]; }
}

- (void)entryTapped:(id)sender {
    if (_opening) { return; }
    _opening = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ self->_opening = NO; });

    UIViewController *settingsVC = [self findSettingsViewController];
    CAPSettingsViewController *page = [[CAPSettingsViewController alloc] init];

    if (settingsVC && settingsVC.navigationController) {
        [settingsVC.navigationController pushViewController:page animated:YES];
        return;
    }

    page.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                     target:page
                                                     action:@selector(closeTapped:)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:page];
    UIViewController *top = settingsVC;
    if (!top) {
        UIWindow *key = [UIApplication sharedApplication].keyWindow;
        top = key.rootViewController;
        while (top.presentedViewController) { top = top.presentedViewController; }
    }
    if (top) { [top presentViewController:nav animated:YES completion:nil]; }
}

- (void)installAppearSwizzle {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [UIViewController class];
        Method orig = class_getInstanceMethod(cls, @selector(viewDidAppear:));
        Method mine = class_getInstanceMethod(cls, @selector(cap_viewDidAppear:));
        if (orig && mine) { method_exchangeImplementations(orig, mine); }
    });
}

@end

@interface UIViewController (CAPAppear)
- (void)cap_viewDidAppear:(BOOL)animated;
@end

@implementation UIViewController (CAPAppear)

- (void)cap_viewDidAppear:(BOOL)animated {
    // 交换之后这个选择器指向的就是系统原来的实现，不会递归。
    [self cap_viewDidAppear:animated];
    [[CAPSettingsEntry shared] refresh];
}

@end

#pragma mark - 启动兜底

// 保活偶尔会被系统或别的 App 打断，这时候路由通知就没了。
// 只要用户自己打开一次 App，这里再判一次路由，把播放补上。

static BOOL CAPPortIsCarOrBluetooth(NSString *portType) {
    if (!portType) { return NO; }
    return [portType isEqualToString:AVAudioSessionPortCarAudio] ||
           [portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
           [portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
           [portType isEqualToString:AVAudioSessionPortBluetoothLE];
}

static void CAPTryStartupPlay(NSString *trigger) {
    // 这两个开关跟「CarPlay 接入 / 蓝牙接入」完全独立，互不影响。
    BOOL anyOutput = CAPBoolValue(kKeyStartupAny, NO);
    BOOL carOrBTOnly = CAPBoolValue(kKeyStartupCarBT, NO);
    if (!anyOutput && !carOrBTOnly) { return; }

    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    [session setActive:YES error:&error];
    if (error) { CAPLog(@"启动判断：激活音频会话失败 %@", error.localizedDescription); }

    AVAudioSessionPortDescription *output = session.currentRoute.outputs.firstObject;
    if (!output) {
        CAPLog(@"启动判断：读不到当前输出");
        return;
    }
    CAPLog(@"启动判断：当前输出 %@（%@）", output.portName ?: @"未知设备", output.portType);

    if (anyOutput) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            CAPFirePlayback([NSString stringWithFormat:@"%@ → 任何输出", trigger]);
        });
        return;
    }

    // 只认车机 / 蓝牙：外放、耳机这些不播。
    if (!CAPPortIsCarOrBluetooth(output.portType)) {
        CAPLog(@"启动判断：当前不是车机或蓝牙，按开关不播放");
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CAPFirePlayback([NSString stringWithFormat:@"%@ → 车机/蓝牙", trigger]);
    });
}

#pragma mark - 入口

static BOOL CAPIsTargetApp(void) {
    NSString *exe = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleExecutable"];
    if ([exe isEqualToString:kCodaExecutableName]) { return YES; }
    return [NSProcessInfo.processInfo.processName isEqualToString:kCodaExecutableName];
}

__attribute__((constructor))
static void CAPInitialize(void) {
    @autoreleasepool {
        if (!CAPIsTargetApp()) { return; }

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserverForName:AVAudioSessionRouteChangeNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            CAPHandleRouteChange(note.userInfo);
        }];

        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            // 只有当前正走在车机/蓝牙上才值得保活，普通拔耳机、外放听歌不折腾。
            AVAudioSessionPortDescription *output = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
            if (!output) { return; }
            BOOL carOrBT = [output.portType isEqualToString:AVAudioSessionPortCarAudio] ||
                           [output.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
                           [output.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
                           [output.portType isEqualToString:AVAudioSessionPortBluetoothLE];
            if (carOrBT) { CAPKeepAliveStart(@"App 进入后台"); }
        }];

        [center addObserverForName:UIApplicationWillEnterForegroundNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            CAPKeepAliveStop(@"回到前台");
        }];

        // 被电话、短视频、系统提示音打断后，静音循环会被暂停且不会自己恢复，
        // 保活就悄悄失效了 —— 中断结束时补一次启动。
        [center addObserverForName:AVAudioSessionInterruptionNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            NSNumber *typeNumber = note.userInfo[AVAudioSessionInterruptionTypeKey];
            AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNumber.unsignedIntegerValue;
            if (type != AVAudioSessionInterruptionTypeEnded) {
                CAPLog(@"音频被中断，等待中断结束");
                return;
            }
            if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) { return; }
            CAPLog(@"中断结束，尝试恢复后台保活");
            CAPKeepAliveStart(@"中断结束");
        }];

        // App 自己启动/回到前台时再判一次路由（保活失效后的兜底）。
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            static NSTimeInterval lastCheck = 0;
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - lastCheck < 8.0) { return; }
            lastCheck = now;
            CAPTryStartupPlay(@"App 回到前台");
        }];

        CAPConfig *config = CAPLoadConfig();
        CAPLog(@"已加载 v%s（CarPlay %@，蓝牙 %@，蓝牙模式 %@，保活 %@，保活时长 %@）",
               CAP_VERSION,
               config.autoPlayCarPlay ? @"开" : @"关",
               config.autoPlayBluetooth ? @"开" : @"关",
               config.anyBluetoothDevice ? @"所有设备" : @"仅白名单",
               config.keepAlive ? @"开" : @"关",
               CAPKeepAliveMinutesLabel(CAPKeepAliveMinutes()));

#ifndef CAP_MERGED
        dispatch_async(dispatch_get_main_queue(), ^{
            [[CAPSettingsEntry shared] start];
        });
#endif
    }
}