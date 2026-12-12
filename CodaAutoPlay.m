//
//  CodaAutoPlay.m
//  CodaAutoPlay — 让 Coda 在车载蓝牙 / CarPlay 接入时自动继续上次播放。
//
//  设计原则：只使用 Apple 的稳定公开接口（AVAudioSession 路由通知）与
//  MediaRemote 的播放指令，不依赖 Coda 内部的任何 Swift 类、方法或符号。
//  因此 Coda 更新后重新注入即可，无需修改本文件。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <unistd.h>
#import <stdarg.h>

static NSString *const CAPConfigFileName = @"CodaAutoPlay.plist";
static NSString *const CAPLogFileName    = @"CodaAutoPlay.log";

#pragma mark - 配置

@interface CAPConfig : NSObject
@property (nonatomic) BOOL autoPlayCarPlay;
@property (nonatomic) BOOL autoPlayBluetooth;
@property (nonatomic) BOOL bluetoothAnyDevice;
@property (nonatomic) BOOL autoPlayOnLaunch;
@property (nonatomic) BOOL showAlert;
@property (nonatomic) BOOL debug;
@property (nonatomic) NSTimeInterval settleDelay;
@property (nonatomic) NSTimeInterval cooldown;
@property (nonatomic, copy) NSArray<NSString *> *bluetoothWhitelist;
@end

@implementation CAPConfig
@end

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

    NSString *path = [CAPDocumentsPath() stringByAppendingPathComponent:CAPLogFileName];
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

static CAPConfig *CAPLoadConfig(void) {
    CAPConfig *config = [[CAPConfig alloc] init];
    config.autoPlayCarPlay = YES;
    config.autoPlayBluetooth = YES;
    config.bluetoothAnyDevice = YES;
    config.autoPlayOnLaunch = NO;
    config.showAlert = NO;
    config.debug = NO;
    config.settleDelay = 1.5;
    config.cooldown = 30.0;
    config.bluetoothWhitelist = @[];

    // 两个位置都认：Documents 里的优先（可随时改），
    // 其次是 App 包内的（打包 IPA 时直接塞进去，改完重签即可）。
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                           [CAPDocumentsPath() stringByAppendingPathComponent:CAPConfigFileName]];
    if (![plist isKindOfClass:[NSDictionary class]]) {
        NSString *bundled = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:CAPConfigFileName];
        plist = [NSDictionary dictionaryWithContentsOfFile:bundled];
    }
    if (![plist isKindOfClass:[NSDictionary class]]) {
        return config;
    }

    id value = nil;
    if ((value = plist[@"autoPlayCarPlay"]))      { config.autoPlayCarPlay = [value boolValue]; }
    if ((value = plist[@"autoPlayBluetooth"]))    { config.autoPlayBluetooth = [value boolValue]; }
    if ((value = plist[@"bluetoothAnyDevice"]))   { config.bluetoothAnyDevice = [value boolValue]; }
    if ((value = plist[@"autoPlayOnLaunch"]))     { config.autoPlayOnLaunch = [value boolValue]; }
    if ((value = plist[@"showAlert"]))            { config.showAlert = [value boolValue]; }
    if ((value = plist[@"debug"]))                { config.debug = [value boolValue]; }
    if ((value = plist[@"settleDelay"]))          { config.settleDelay = [value doubleValue]; }
    if ((value = plist[@"cooldown"]))             { config.cooldown = [value doubleValue]; }
    if ((value = plist[@"bluetoothWhitelist"]) && [value isKindOfClass:[NSArray class]]) {
        config.bluetoothWhitelist = value;
    }
    if (config.settleDelay < 0.2) { config.settleDelay = 0.2; }
    if (config.cooldown < 0.0)    { config.cooldown = 0.0; }
    return config;
}

static BOOL CAPBluetoothAllowed(CAPConfig *config, NSString *portName) {
    if (config.bluetoothAnyDevice) { return YES; }
    if (!portName.length) { return NO; }
    for (NSString *name in config.bluetoothWhitelist) {
        if (![name isKindOfClass:[NSString class]] || !name.length) { continue; }
        if ([portName.lowercaseString containsString:name.lowercaseString]) { return YES; }
    }
    return NO;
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

static void CAPShowAlert(NSString *text) {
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

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"CodaAutoPlay"
                                                                      message:text
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [alert dismissViewControllerAnimated:YES completion:nil];
        });
    });
}

static void CAPFirePlayback(CAPConfig *config, NSString *reasonText) {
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
        if (config.showAlert) {
            CAPShowAlert([NSString stringWithFormat:@"%@\n已发送播放指令", reasonText]);
        }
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
                if (config.showAlert) {
                    CAPShowAlert([NSString stringWithFormat:@"%@\n但其他 App 正在播放，已跳过", reasonText]);
                }
                return;
            }
            wakeAndPlay();
        });
    });
}

#pragma mark - 路由变化

static NSString *gConsumedKey = nil;
static NSUInteger gGeneration = 0;
static NSTimeInterval gLastFireTime = 0;

static void CAPHandleRouteChange(NSDictionary *userInfo) {
    NSNumber *reasonNumber = userInfo[AVAudioSessionRouteChangeReasonKey];
    if (!reasonNumber) { return; }
    AVAudioSessionRouteChangeReason reason = (AVAudioSessionRouteChangeReason)reasonNumber.unsignedIntegerValue;

    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
        // 车机 / 蓝牙断开：清掉“本次连接已处理”的标记，允许下次重连再触发。
        CAPLog(@"输出设备断开，重置状态");
        gConsumedKey = nil;
        gGeneration++;
        return;
    }

    if (reason != AVAudioSessionRouteChangeReasonNewDeviceAvailable) {
        return;
    }

    AVAudioSessionPortDescription *output = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if (!output) { return; }

    CAPConfig *config = CAPLoadConfig();
    NSString *kind = nil;
    NSString *display = nil;

    if ([output.portType isEqualToString:AVAudioSessionPortCarAudio]) {
        if (!config.autoPlayCarPlay) {
            CAPLog(@"CarPlay 接入，但开关是关闭的");
            return;
        }
        kind = @"carplay";
        display = @"CarPlay 已连接";
    } else if ([output.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
               [output.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
               [output.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
        if (!config.autoPlayBluetooth) {
            CAPLog(@"蓝牙接入（%@），但开关是关闭的", output.portName);
            return;
        }
        if (!CAPBluetoothAllowed(config, output.portName)) {
            CAPLog(@"蓝牙设备「%@」不在车载白名单里，跳过", output.portName);
            return;
        }
        kind = @"bluetooth";
        display = [NSString stringWithFormat:@"车载蓝牙已连接（%@）", output.portName ?: @"未知设备"];
    } else {
        return;
    }

    NSString *key = [NSString stringWithFormat:@"%@|%@", kind, output.portName ?: @""];
    if (gConsumedKey && [gConsumedKey isEqualToString:key]) {
        // 同一次连接里 A2DP / HFP 会连续来两次，这里只认第一次。
        return;
    }
    gConsumedKey = key;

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
        CAPFirePlayback(config, display);
    });
}

#pragma mark - 入口

__attribute__((constructor))
static void CAPInitialize(void) {
    @autoreleasepool {
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserverForName:AVAudioSessionRouteChangeNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            CAPHandleRouteChange(note.userInfo);
        }];

        CAPConfig *config = CAPLoadConfig();
        CAPLog(@"已加载 v1.0.0（CarPlay %@，蓝牙 %@，白名单 %lu 个）",
               config.autoPlayCarPlay ? @"开" : @"关",
               config.autoPlayBluetooth ? @"开" : @"关",
               (unsigned long)config.bluetoothWhitelist.count);

        if (!config.autoPlayOnLaunch) { return; }

        // 冷启动补一次判断：CarPlay 场景直接把 App 拉起来时，
        // 路由变化通知可能已经发生过了，这里按当前输出端口补发。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSDictionary *synthetic = @{ AVAudioSessionRouteChangeReasonKey:
                                             @(AVAudioSessionRouteChangeReasonNewDeviceAvailable) };
            CAPHandleRouteChange(synthetic);
        });
    }
}