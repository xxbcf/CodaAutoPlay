# CodaAutoPlay

给 [Coda](https://github.com/LINKKDON/Coda)（原生 SwiftUI 音乐客户端，Bundle ID `wow.caicai.coda`）用的注入式 dylib：**车载蓝牙或 CarPlay 接上时，自动继续上次没听完的那首歌。**

不修改 Coda 源码，也不 hook 它的任何 Swift 类。Coda 每次更新，你只要把同一个 dylib 重新注入进新 IPA 即可，本仓库不用跟着改。

## 它做什么

- **CarPlay 接入自动播放**：检测到音频路由切到 `AVAudioSessionPortCarAudio`。
- **车载蓝牙接入自动播放**：检测到 `BluetoothA2DP` / `BluetoothHFP` / `BluetoothLE`，可限定设备白名单。
- **接着上次的播**：只是给系统发一条“播放”指令，由 Coda 自己的恢复逻辑接住，从上次的歌曲和进度继续，不重头开始。
- **防重复触发**：同一次“上车”只认一次。无线 CarPlay 会先连车机蓝牙、再切到 CarPlay，这两条通知共用同一个会话标记，不会连播两次；断开后标记重置。
- **锁屏也能接住**：进后台时放一段听不见的静音循环，避免 Coda 暂停后进程被系统冻结、收不到蓝牙重连的路由通知。可在设置页关掉。
- **设置页入口**：Coda 的「设置」页左上角多一个「车载播放」按钮，点进去是插件自己的设置页，开关和蓝牙白名单都在里面改，**改完立刻生效，不用重签名重装**。

## 它做不到什么

- **Coda 被系统杀掉后叫不醒它**。dylib 只在 Coda 进程里存在，App 没运行就不会有任何反应。要真正的“上车必响”得写 SpringBoard 插件去拉起 App，那是越狱方案。
- **改不了“随机播放”状态**。外部只能发播放/暂停这类指令，控制不了 Coda 内部的 shuffle 开关。上次是随机模式，恢复后还是随机。

## 使用

### 1. 拿到 dylib

产物文件名带版本号，版本号来自仓库根的 `VERSION` 文件，例如 `CodaAutoPlay-v1.2.1.dylib`。

两种方式，任选：

- **GitHub Actions**：仓库的 Actions 页面 → 最新一次 `Build dylib` → 页面底部 Artifacts → 下载 `CodaAutoPlay-dylib.zip`，解压得到对应版本号的 dylib。
- **Release**：仓库 Releases 里每个版本都挂着一份对应文件名的 dylib，点开就下。
- **本地编译**（需要 macOS + Xcode）：

  ```bash
  ./build.sh              # 用 VERSION 文件里的版本号
  VERSION=1.3.0 ./build.sh  # 或者临时指定
  ```

### 2. 注入

全能签等自签工具里导入 Coda 的**未签名 IPA**，添加 dylib 注入。注入路径要和文件名一致，比如这一版：

```
注入路径：@executable_path/Frameworks/CodaAutoPlay-v1.2.1.dylib
```

签名安装即可。dylib 是 arm64，最低 iOS 16.0，和 Coda 的要求一致。

Coda 更新后重复这一步：下载新 IPA → 注入同一个（或更新版本的）dylib → 签名安装。dylib 的 install_name 与文件名保持一致，所以注入路径照着当前文件名抄就行。

### 3. 设置

进 Coda 的「设置」页，左上角会多一个 **「车载播放」** 按钮，点进去：

| 位置 | 内容 |
| --- | --- |
| 自动播放 | `CarPlay 接入时自动播放`、`车载蓝牙接入时自动播放`、`锁屏/后台保活` 三个独立开关 |
| 蓝牙触发方式 | `所有蓝牙设备都播放` / `仅白名单内的蓝牙`，二选一（打勾） |
| 车机蓝牙白名单 | 列表逐条显示，左滑删除；底部两行：`添加当前设备`（把现在连着的设备名一键加进去）、`手动添加…`（自己输入片段） |

设置存在 App 的 `NSUserDefaults` 里，点开关即时写入，不需要重启 App 或重打包。注意：自签重装会清空沙盒，白名单会丢——重装后重新加一次即可。

白名单是按 `portName` 做**不区分大小写的包含匹配**，写 `Car`、`BMW`、`大众` 这类片段都行。页脚会显示当前音频输出的设备名和类型，方便你照着填。

**为什么要单独给蓝牙做白名单**：因为无线 CarPlay 一定是先建立蓝牙连接（HFP）再切到 `carAudio`。如果你的车机蓝牙和家里音箱、耳机共用一个名字前缀，白名单能防止“上车前戴耳机”这种误触发。

可选的高级项仍可通过 `CodaAutoPlay.plist` 覆盖（放在 `Payload/Coda.app/CodaAutoPlay.plist`，打包时塞进去），只影响两个时间参数：

```xml
<key>settleDelay</key> <real>1.5</real>  <!-- 等路由抖完再播放，秒 -->
<key>cooldown</key>    <real>30</real>   <!-- 两次触发的最小间隔，秒 -->
```

### 4. 排查

日志写在 `Documents/CodaAutoPlay.log`，同时走 `NSLog`，每次判断是触发还是跳过都会记一行原因（开关关着 / 不在白名单 / 本次已触发 / 别的 App 在放）。没有越狱时用 Xcode 的 Devices 窗口连 USB 看 console 最方便。

## 原理

```
AVAudioSessionRouteChangeNotification
        │
        ├─ oldDeviceUnavailable  → 本次会话标记清零（可以重新触发）
        └─ newDeviceAvailable
              ├─ portType == carAudio              → 看 CarPlay 开关
              └─ portType == bluetoothA2DP/HFP/LE  → 看蓝牙开关 + 白名单
              │
              ├─ 本次会话已触发过？→ 丢弃（解决蓝牙→CarPlay 连播两次）
              ├─ 延迟 settleDelay 秒（避开 HFP→A2DP 抖动）
              └─ MediaRemote：
                   ├─ 查询 Now Playing 是不是自己
                   ├─ 别的 App 正在放 → 放弃
                   └─ MRMediaRemoteSendCommand(kMRPlay)
                              ↓
                       Coda 的远程指令处理 → 恢复上次歌曲与进度
```

设置页入口（照抄 CodaTweak 的思路）：Coda 的设置页是 SwiftUI，插不进一行列表，所以挂一个 `UIBarButtonItem` 到设置页的 `navigationItem.leftBarButtonItems`，点击 `push` 一个自己的 `UITableViewController`。定位设置页靠标题含「设置」，定位不到时退而在可见导航栏上贴一个按钮（tag 9101）。

之所以不 hook Coda 内部：它是纯 Swift 的 `final class`，方法走直接调用，只能按符号名打补丁，一旦上游重构就全废。而上面这两个接口是 Apple 的，Coda 怎么改都不影响。

MediaRemote 是私有框架，通过 `dlopen` / `dlsym` 动态取符号，不产生硬链接依赖，取不到就安静退出。

## 兼容性

- Coda 0.1.x（iOS 16+，arm64）
- 只在 iPhone / iPad 上生效，macOS 端不需要

## 免责

仅供个人自用与研究。使用私有框架、注入第三方 App、自签安装均可能导致账号或设备风险，后果自负。Coda 以 AGPL-3.0 发布，本项目只做运行时注入，不包含其任何源码。

## License

MIT