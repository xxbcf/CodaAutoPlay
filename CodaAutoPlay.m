//
//  CodaAutoPlay.m
//  CodaAutoPlay — 打开 Coda 时，若当前输出是车机（CarPlay）或蓝牙，就自动播放。
//
//  只做一件事：App 启动 / 回到前台的时候看一眼当前音频路由，命中就发一条播放指令。
//  不监听路由变化、不做后台保活、不区分设备白名单 —— 触发交给系统的快捷指令自动化，
//  由它负责把 App 拉起来，这里只负责“起来之后接着放”。
//
//  设置入口：Coda 设置页左上角「车载播放」，里面一个开关。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <unistd.h>
#import <stdarg.h>

static NSString *const kCodaExecutableName = @"CodaIOS";
static NSString *const kKeyAutoPlayOnLaunch = @"CodaAutoPlay.autoPlayOnLaunch";
static NSString *const kLogFileName = @"CodaAutoPlay.log";

#ifndef CAP_VERSION
#define CAP_VERSION "dev"
#endif

// 兜底贴在导航栏上的按钮 tag（找不到 navigationItem 时才用）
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

#pragma mark - 配置

static BOOL CAPAutoPlayOnLaunch(void) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:kKeyAutoPlayOnLaunch];
    return value ? [value boolValue] : YES;     // 默认开
}

#pragma mark - 路由

static BOOL CAPPortIsCarOrBluetooth(NSString *portType) {
    if (!portType) { return NO; }
    return [portType isEqualToString:AVAudioSessionPortCarAudio] ||
           [portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
           [portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
           [portType isEqualToString:AVAudioSessionPortBluetoothLE];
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

/// 刚启动时会话还没激活，currentRoute 可能报不出车机，先临时激活一次再读。
static AVAudioSessionPortDescription *CAPActivateAndReadOutput(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    [session setActive:YES error:&error];
    if (error) { CAPLog(@"激活音频会话失败：%@", error.localizedDescription); }
    return session.currentRoute.outputs.firstObject;
}

#pragma mark - MediaRemote

typedef void (^CAPPIDHandler)(int pid);
typedef void (^CAPPlayingHandler)(Boolean playing);

typedef void (*CAPGetPIDFn)(dispatch_queue_t queue, CAPPIDHandler handler);
typedef void (*CAPGetPlayingFn)(dispatch_queue_t queue, CAPPlayingHandler handler);
typedef Boolean (*CAPSendCommandFn)(unsigned int command, CFDictionaryRef options);
typedef void (*CAPSetCanBeNowPlayingFn)(Boolean canBeNowPlaying);

// kMRPlay 就是 0，不引私有头文件。
static const unsigned int CAPCommandPlay = 0;

static void CAPFirePlayback(NSString *reasonText) {
    void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (!handle) {
        CAPLog(@"拉不起 MediaRemote，放弃这次播放");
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
        sendPlay();
        return;
    }

    dispatch_queue_t queue = dispatch_get_main_queue();
    getPID(queue, ^(int pid) {
        if (pid == (int)getpid()) {
            CAPLog(@"Coda 已经是 Now Playing，直接继续播放");
            sendPlay();
            return;
        }
        if (!getPlaying) {
            CAPLog(@"Now Playing 不是自己，先接管再播放");
            wakeAndPlay();
            return;
        }
        getPlaying(queue, ^(Boolean playing) {
            if (playing) {
                CAPLog(@"别的 App 正在播放，不打断");
                return;
            }
            wakeAndPlay();
        });
    });
}

#pragma mark - 启动时判断

// 一次前台激活只允许触发一次，避免从控制中心/通知栏回来又响一遍。
static NSTimeInterval gLastAttempt = 0;
static BOOL gAttemptedThisActivation = NO;

static void CAPTryAutoPlay(NSString *trigger, BOOL force) {
    if (!CAPAutoPlayOnLaunch()) {
        CAPLog(@"%@：设置页开关是关的，跳过", trigger);
        return;
    }
    if (gAttemptedThisActivation && !force) { return; }

    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - gLastAttempt < 8.0 && !force) { return; }
    gAttemptedThisActivation = YES;
    gLastAttempt = now;

    AVAudioSessionPortDescription *output = CAPActivateAndReadOutput();
    if (!output) {
        CAPLog(@"%@：读不到当前输出，跳过", trigger);
        return;
    }
    CAPLog(@"%@：当前输出 %@（%@）", trigger, output.portName ?: @"未知设备", CAPRouteKindLabel(output));

    if (!CAPPortIsCarOrBluetooth(output.portType)) {
        CAPLog(@"%@：不是车机也不是蓝牙，不播放", trigger);
        return;
    }

    // 启动瞬间路由偶尔还在切换，等一拍再发，避免被系统丢掉。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CAPFirePlayback([NSString stringWithFormat:@"%@ → 车机/蓝牙", trigger]);
    });
}

#pragma mark - 插件设置页

@interface CAPSettingsViewController : UITableViewController
@end

@implementation CAPSettingsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) { self.title = @"车载播放"; }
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

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 1 : 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"自动播放" : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"打开 Coda（或从后台切回来）时，如果当前音频输出是车机或蓝牙，就自动继续上次播放。\n\n触发交给系统的快捷指令自动化：在自动化里加「蓝牙连上车机 → 打开 App」，锁屏时点一下弹出的按钮解锁进入，这边接着放。";
    }
    return [NSString stringWithFormat:@"当前输出：%@", CAPCurrentOutputDescription()];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell" forIndexPath:indexPath];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryView = nil;
    cell.textLabel.text = @"打开 App 时自动播放";
    cell.textLabel.textColor = [UIColor labelColor];

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = CAPAutoPlayOnLaunch();
    [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)toggleChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.on forKey:kKeyAutoPlayOnLaunch];
    [[NSUserDefaults standardUserDefaults] synchronize];
    CAPLog(@"设置页：打开 App 时自动播放 = %@", sender.on ? @"开" : @"关");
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

        CAPLog(@"已加载 v%s（打开 App 自动播放 %@）", CAP_VERSION, CAPAutoPlayOnLaunch() ? @"开" : @"关");

        // 冷启动：等 Coda 自己的音频会话起来之后再判断，太早读到的还是扬声器。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            CAPTryAutoPlay(@"冷启动", YES);
        });

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            gAttemptedThisActivation = NO;
            CAPTryAutoPlay(@"回到前台", NO);
        }];

        dispatch_async(dispatch_get_main_queue(), ^{
            [[CAPSettingsEntry shared] start];
        });
    }
}