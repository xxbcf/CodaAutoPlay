# CodaAutoPlay

给 [Coda](https://github.com/LINKKDON/Coda)（原生 SwiftUI 音乐客户端，Bundle ID `wow.caicai.coda`）用的注入式 dylib：**打开 App 时，如果音频输出正走在车机或蓝牙上，就自动继续上次播放。**

不修改 Coda 源码，也不 hook 它的 Swift 类。Coda 每次更新，只要把同一个 dylib 重新注入新 IPA，本仓库不用跟着改。

## 它做什么

- **打开 App 就检查一次路由**：冷启动、以及从后台切回前台的时候，读一下 `AVAudioSession` 当前输出。
- **命中才播**：只有输出是 `carAudio`（CarPlay）或 `BluetoothA2DP/HFP/LE` 时才发播放指令，平时在手机上点开不会突然响。
- **接着上次的播**：走 MediaRemote 发一条播放命令，由 Coda 自己的恢复逻辑接住，从上次的歌曲和进度继续。
- **设置页开关**：Coda 设置页左上角「车载播放」，里面一个开关，改完立刻生效。

## 它不做什么（这一版刻意砍掉了）

- **不监听路由变化**：开车途中断开蓝牙再重连，这一版不会自动恢复播放。
- **不做后台保活**：App 被系统冻结后不会自己醒过来。
- **不做设备白名单**：判断依据只有“输出类型”，不区分是哪台车。

这些场景交给**快捷指令自动化**处理：给 Coda 配一条「蓝牙连上车机 → 打开 App」的自动化。你上车点亮屏幕、点一下弹出的提示解锁进入 Coda，dylib 在启动时判定路由并播放。

## 使用

### 1. 拿到 dylib

产物文件名带版本号，版本号来自仓库根的 `VERSION` 文件，例如 `CodaAutoPlay-v1.3.0.dylib`。

- **Release**：仓库 Releases 里每个版本挂着一份对应文件名的 dylib，点开就下。
- **GitHub Actions**：Actions → 最新一次 `Build dylib` → Artifacts。
- **本地编译**（需要 macOS + Xcode）：`./build.sh`，或 `VERSION=1.3.1 ./build.sh` 临时指定版本。

### 2. 注入

全能签等自签工具里导入 Coda 的**未签名 IPA**，添加 dylib 注入。注入路径要和文件名一致：

```
注入路径：@executable_path/Frameworks/CodaAutoPlay-v1.3.0.dylib
```

dylib 的 install_name 与文件名保持一致，替换成你实际下载的那个名字即可。签名安装。

dylib 是 arm64，最低 iOS 16.0，和 Coda 的要求一致。

### 3. 配快捷指令自动化

1. 快捷指令 → 自动化 → 新建 → 「蓝牙」，选你的车机设备。
2. 动作加「打开 App」，选 Coda。
3. 关掉「运行前询问」，选立即运行。

锁屏状态下系统不会直接把 App 拉到前台，通常需要你点亮屏幕、点一下通知/提示、解锁后才进入 Coda —— 进去的那一刻 dylib 判定路由，开始播放。

### 4. 排查

日志写在 `Documents/CodaAutoPlay.log`，同时走 `NSLog`。每次打开 App 都会记一行判定结果，比如：

```
已加载 v1.3.0（打开 App 自动播放 开）
冷启动：当前输出 车机名 · 蓝牙
已发送播放指令（冷启动 → 车机/蓝牙），返回值 1
```

如果写的是「不是车机也不是蓝牙，不播放」，说明启动那一瞬间音频还走在扬声器上；如果是「别的 App 正在播放，不打断」，说明 Apple Music 之类抢了 Now Playing。

## 原理

```
App 启动 / 回到前台
      │
      ├─ 设置页开关是否打开？
      ├─ 激活 AVAudioSession，读 currentRoute
      ├─ 是 carAudio / bluetoothA2DP / HFP / LE ？
      │      ├─ 否 → 什么都不做
      │      └─ 是 → 等 1.2 秒（避开启动瞬间的路由抖动）
      └─ MediaRemote：
             ├─ 查询 Now Playing 是不是自己
             ├─ 别家正在放 → 放弃，不抢
             └─ MRMediaRemoteSendCommand(kMRPlay)
                        ↓
                 Coda 恢复上次歌曲与进度
```

之所以不 hook Coda 内部：它是纯 Swift 的 `final class`，方法走直接调用，只能按符号名打补丁，上游一重构就全废。上面这两个接口是 Apple 的，Coda 怎么改都不影响。

MediaRemote 是私有框架，通过 `dlopen` / `dlsym` 动态取符号，不产生硬链接依赖。

## 已知限制

- **上滑强退后无法被拉起**：iOS 不允许把用户主动强退的 App 重新唤起，播放指令也没有接收方。要它工作，Coda 得在后台活着。
- **改不了随机播放状态**：外部只能发播放/暂停，控制不了 Coda 内部的 shuffle。
- **CarPlay 里不会出现 Coda**：自签重签会丢掉 CarPlay entitlement，它只能作为手机 App 被打开。

## 免责

仅供个人自用与研究。使用私有框架、注入第三方 App、自签安装均可能导致账号或设备风险，后果自负。Coda 以 AGPL-3.0 发布，本项目只做运行时注入，不包含其任何源码。

## License

MIT