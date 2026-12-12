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
static NSString *const kKeySettleDelay  = @"CodaAutoPlay.settleDelay";
static NSString *const kKeyCooldown     = @"CodaAutoPlay.cooldown";

static NSString *const kLogFileName = @"CodaAutoPlay.log";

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
        [handle closeHandle];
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

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 2;                              // CarPlay / 蓝牙
        case 1: return 2;                              // 所有设备 / 仅白名单
        case 2: return self.devices.count + 2;         // 白名单 + 添加当前设备 + 手动添加
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"自动播放";
        case 1: return @"蓝牙触发方式";
        case 2: return @"车机蓝牙白名单";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0:
            return @"接上车机后自动继续上次播放的那首歌和进度。Coda 需要还在运行（前台或后台），被系统彻底结束掉时无法唤起。";
        case 1:
            return @"无线 CarPlay 会先连上车机蓝牙再切到 CarPlay，这两种接入只算一次，不会重复播放。选「仅白名单」时，只有名字匹配下面列表的蓝牙才会触发。";
        case 2:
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
        BOOL anyRow = (indexPath.row == 0);
        BOOL selected = anyRow ? CAPBoolValue(kKeyAnyDevice, YES) : !CAPBoolValue(kKeyAnyDevice, YES);
        cell.textLabel.text = anyRow ? @"所有蓝牙设备都播放" : @"仅白名单内的蓝牙";
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }

    if (indexPath.section == 2) {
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
    NSString *key = (sender.tag == 100) ? kKeyCarPlay : kKeyBluetooth;
    [[NSUserDefaults standardUserDefaults] setBool:sender.on forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
    CAPLog(@"设置页：%@ = %@", key, sender.on ? @"开" : @"关");
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 2 && indexPath.row < (NSInteger)self.devices.count;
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

    if (indexPath.section == 1) {
        BOOL anyDevice = (indexPath.row == 0);
        [[NSUserDefaults standardUserDefaults] setBool:anyDevice forKey:kKeyAnyDevice];
        [[NSUserDefaults standardUserDefaults] synchronize];
        CAPLog(@"设置页：蓝牙触发方式 = %@", anyDevice ? @"所有设备" : @"仅白名单");
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:1]
                 withRowAnimation:UITableViewRowAnimationNone];
        return;
    }

    if (indexPath.section == 2) {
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
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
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

static const NSInteger kSettingsEntryButtonTag = 9101;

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

        CAPConfig *config = CAPLoadConfig();
        CAPLog(@"已加载 v1.1.0（CarPlay %@，蓝牙 %@，蓝牙模式 %@）",
               config.autoPlayCarPlay ? @"开" : @"关",
               config.autoPlayBluetooth ? @"开" : @"关",
               config.anyBluetoothDevice ? @"所有设备" : @"仅白名单");

        dispatch_async(dispatch_get_main_queue(), ^{
            [[CAPSettingsEntry shared] start];
        });
    }
}