# CodaAutoPlay

给 [Coda](https://github.com/LINKKDON/Coda)（原生 SwiftUI 音乐客户端，Bundle ID `wow.caicai.coda`）用的注入式 dylib：**车载蓝牙或 CarPlay 接上时，自动继续上次没听完的那首歌。**

不修改 Coda 源码，也不 hook 它的任何 Swift 类。Coda 每次更新，你只要把同一个 dylib 重新注入进新 IPA 即可，本仓库不用跟着改。

## 它做什么

- **CarPlay 接入自动播放**：检测到音频路由切到 `AVAudioSessionPortCarAudio`。
- **车载蓝牙接入自动播放**：检测到 `BluetoothA2DP` / `BluetoothHFP` / `BluetoothLE`，可限定设备白名单。
- **接着上次的播**：只是给系统发一条“播放”指令，由 Coda 自己的恢复逻辑接住，从上次的歌曲和进度继续，不重头开始。
- **防重复触发**：同一次连接只认一次（A2DP 和 HFP 连着来两条也只算一条）；断开后重置；30 秒冷却；其他 App 正在播放时主动放弃，不抢。

## 它做不到什么

- **Coda 被系统杀掉后叫不醒它**。dylib 只在 Coda 进程里存在，App 没运行就不会有任何反应。要真正的“上车必响”得写 SpringBoard 插件去拉起 App，那是越狱方案。
- **改不了“随机播放”状态**。外部只能发播放/暂停这类指令，控制不了 Coda 内部的 shuffle 开关。上次是随机模式，恢复后还是随机。
- **没有设置界面**。开关靠配置文件，改完重新打包注入。

## 使用

### 1. 拿到 dylib

两种方式，任选：

- **GitHub Actions**：仓库的 Actions 页面 → 最新一次 `Build dylib` → 页面底部 Artifacts → 下载 `CodaAutoPlay-dylib.zip`，解压得到 `CodaAutoPlay.dylib`。
- **本地编译**（需要 macOS + Xcode）：

  ```bash
  ./build.sh
  ```

打 tag（`v1.0.0` 这种）会额外把 dylib 挂到 Release 里。

### 2. 注入

全能签等自签工具里导入 Coda 的**未签名 IPA**，添加 dylib 注入：

```
注入路径：@executable_path/Frameworks/CodaAutoPlay.dylib
```

签名安装即可。dylib 是 arm64，最低 iOS 16.0，和 Coda 的要求一致。

Coda 更新后重复这一步：下载新 IPA → 注入同一个 dylib → 签名安装。

### 3. 配置（可选）

默认值开箱可用：CarPlay 和蓝牙都会触发，任何蓝牙设备都算。想收紧的话，把 `CodaAutoPlay.plist` 放到下面任一位置：

- App 沙盒的 `Documents/CodaAutoPlay.plist`（优先级高，能改就不用重签）
- `Payload/Coda.app/CodaAutoPlay.plist`（打包 IPA 时塞进去）

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>autoPlayCarPlay</key>    <true/>   <!-- CarPlay 接入时自动播放 -->
    <key>autoPlayBluetooth</key>  <true/>   <!-- 蓝牙接入时自动播放 -->
    <key>bluetoothAnyDevice</key> <true/>   <!-- 关掉后只认白名单 -->
    <key>bluetoothWhitelist</key>
    <array>
        <string>Car</string>
    </array>
    <key>autoPlayOnLaunch</key>   <false/>  <!-- 冷启动时也补判一次当前路由 -->
    <key>settleDelay</key>        <real>1.5</real>  <!-- 等路由抖完再播放，秒 -->
    <key>cooldown</key>           <real>30</real>   <!-- 两次触发的最小间隔，秒 -->
    <key>showAlert</key>          <false/>  <!-- 触发时弹窗，调试用 -->
</dict>
</plist>
```

（XML 里不能写注释时把上面 `<!-- -->` 去掉即可，仓库根的 `CodaAutoPlay.plist` 是一份可直接用的成品。）

白名单是按 `portName` 做**不区分大小写的包含匹配**，写 `Car`、`BMW`、`大众` 这类片段都行。

### 4. 排查

日志写在 `Documents/CodaAutoPlay.log`，同时走 `NSLog`。没有越狱时用 Xcode 的 Devices 窗口连 USB 看 console 最方便；临时调试也可以把 `showAlert` 打开，触发时直接弹窗告诉你它看到了什么。

## 原理

```
AVAudioSessionRouteChangeNotification (reason == NewDeviceAvailable)
        │
        ├─ portType == carAudio              → 车机
        └─ portType == bluetoothA2DP/HFP/LE  → 蓝牙（可查白名单）
        │
        ├─ 同一次连接已处理过？→ 丢弃
        ├─ 延迟 settleDelay 秒（避开 HFP→A2DP 抖动）
        └─ MediaRemote：
             ├─ 查询 Now Playing 是不是自己
             ├─ 别的 App 正在放 → 放弃
             └─ MRMediaRemoteSendCommand(kMRPlay)
                        ↓
                 Coda 的远程指令处理 → 恢复上次歌曲与进度
```

之所以不 hook Coda 内部：它是纯 Swift 的 `final class`，方法走直接调用，只能按符号名打补丁，一旦上游重构就全废。而上面这两个接口是 Apple 的，Coda 怎么改都不影响。

MediaRemote 是私有框架，通过 `dlopen` / `dlsym` 动态取符号，不产生硬链接依赖，取不到就安静退出。

## 兼容性

- Coda 0.1.x（iOS 16+，arm64）
- 只在 iPhone / iPad 上生效，macOS 端不需要

## 免责

仅供个人自用与研究。使用私有框架、注入第三方 App、自签安装均可能导致账号或设备风险，后果自负。Coda 以 AGPL-3.0 发布，本项目只做运行时注入，不包含其任何源码。

## License

MIT