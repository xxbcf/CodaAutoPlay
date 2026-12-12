# CodaAutoPlay v1.4.0（锁屏歌词 + 车载自动播放 合并版）

一个 dylib，两个功能，注入一次就行：

1. **锁屏歌词**（原 `CodaTweak` 的全部功能）
2. **车载自动播放**（连上 CarPlay / 指定蓝牙时自动续播，带后台保活）

注入目标：Coda（`wow.caicai.coda`，可执行文件 `CodaIOS`，iOS 16+）。

## 用哪个文件

下载 Release 里的 `CodaAutoPlay-v1.4.0.dylib`，用全能签注入时**路径要写成**：

```
Frameworks/CodaAutoPlay-v1.4.0.dylib
```

（dylib 里写死了自己的 `install_name`，文件名改了就对不上，注入后闪退。）

## 设置入口在哪里

Coda 内 `设置` 页 → 左上角 **「锁屏歌词」** 按钮 → 打开插件设置页：

- 第 1 段：锁屏歌词开关 + 歌词状态
- 第 2 段：歌词显示在歌名行 / 副标题行
- 第 3 段：歌词来源与顺序
- 第 4 段：歌词快慢微调
- 第 5 段（新增）：**「车载自动播放」** → 点进去是本插件的车载设置页

## 车载自动播放怎么工作

- 监听 `AVAudioSessionRouteChangeNotification`：新设备接入时判断是 `carAudio`（CarPlay）还是蓝牙（A2DP/HFP/LE），命中开关就发 `MediaRemote` 播放指令。
- 如果别的 App 正在播，不会抢；Coda 不是 Now Playing 时会先申请一次。
- 一次“上车”只触发一次（无线 CarPlay 会先连蓝牙再切 carAudio，两个通知算一次）。
- 冷却时间 30 秒，防抖。
- **后台保活**：进后台或在车机/蓝牙上断开时，放一段听不见的静音循环，让进程不被系统挂起 —— 否则锁屏后 Coda 一暂停、音频会话释放，蓝牙重连的通知根本送不到。
- **v1.4.0 新增**：被电话/短视频等打断后，中断结束时自动恢复保活（以前会悄悄失效）。
- **v1.4.0 新增**：App 启动 / 回前台时再判一次当前输出，若是车机或蓝牙就补一次播放（保活没顶住时的兜底）。

## 设置项

| 键 | 说明 | 默认 |
| --- | --- | --- |
| `CodaAutoPlay.autoPlayCarPlay` | CarPlay 接入自动播放 | 开 |
| `CodaAutoPlay.autoPlayBluetooth` | 蓝牙接入自动播放 | 开 |
| `CodaAutoPlay.bluetoothAnyDevice` | 所有蓝牙设备 / 仅白名单 | 所有设备 |
| `CodaAutoPlay.bluetoothWhitelist` | 白名单（设备名包含即命中） | 空 |
| `CodaAutoPlay.keepAlive` | 锁屏/后台保活 | 开 |
| `CodaAutoPlay.settleDelay` | 接入后延迟秒数 | 1.5 |
| `CodaAutoPlay.cooldown` | 两次触发最小间隔 | 30 |

日志：`Documents/CodaAutoPlay.log`

## 已知限制

- Coda 被上滑强退后无法被拉起，所有自动播放都依赖“进程还活着”。
- 自签会丢 CarPlay entitlement，Coda 不会出现在车机界面里，但“蓝牙/CarPlay 接入 → 手机端自动播”照常有效。
- 刷抖音等会让保活中断，v1.4.0 已能在中断结束后自动恢复。
- 蓝牙模式选“所有设备”时，连蓝牙耳机也会触发。

## 构建

本地 macOS 或 Codemagic（`codemagic.yaml`）：

```bash
./build.sh            # 读 VERSION 文件
VERSION=1.4.0 ./build.sh
```

产物：`CodaAutoPlay-v<版本>.dylib`，编译两个源文件 `CodaAutoPlay.m` + `CodaTweak.m`，`-DCAP_MERGED=1` 关闭本插件自带的入口按钮（只留「锁屏歌词」一个入口）。