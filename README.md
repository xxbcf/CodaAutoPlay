# CodaAutoPlay v1.7.0（车载播放 + 车载歌词）

一个 dylib，以**车载播放**为主页，歌词作为其中的一项能力。

注入目标：Coda（`wow.caicai.coda`，可执行文件 `CodaIOS`，iOS 16+）。

## 用哪个文件

下载 Release 里的 `CodaAutoPlay-v1.7.0.dylib`，全能签注入时路径写成：

```
Frameworks/CodaAutoPlay-v1.7.0.dylib
```

（dylib 里写死了自己的 `install_name`，文件名改了会闪退。）

## 入口与页面结构

Coda 内 `设置` 页 → 左上角 **「车载播放」** → 车载播放设置页：

1. **自动播放**：CarPlay 接入时自动播放 / 车载蓝牙接入时自动播放 / 锁屏·后台保活 / 保活时长选（30 分钟 / 2 小时 / 8 小时 / 不限制）
2. **打开 App 时**：车机·蓝牙上才自动播放 / 任何情况下都自动播放（两个独立开关，都默认关）
3. **车载歌词**：车载歌词显示（开关）/ 歌词设置 → / 清空歌词缓存
4. **蓝牙触发方式**：所有蓝牙设备都播放 / 仅白名单内的蓝牙
5. **车机蓝牙白名单**：列表（左滑删除）+ 添加当前设备 + 手动添加

「歌词设置」进去是原来的歌词页：歌词开关与状态、歌词显示在歌名行/副标题行、歌词来源与顺序、歌词快慢微调。

打开 App 时的两个开关跟「接入时自动播放」完全独立：车机·蓝牙那个只认 CarPlay/蓝牙输出，任何情况那个连外放扬声器都播；两个都开以「任何情况」为准。

「清空歌词缓存」会删掉 `Caches/CodaLyricCache.json` 和内存里的歌词，下次播放重新联网查；行尾会显示当前缓存了几首。

## 车载自动播放怎么工作

- 监听 `AVAudioSessionRouteChangeNotification`：新设备接入时判断是 `carAudio`（CarPlay）还是蓝牙（A2DP/HFP/LE），命中开关就发 `MediaRemote` 播放指令。
- 如果别的 App 正在播，不会抢；Coda 不是 Now Playing 时会先申请一次。
- 一次“上车”只触发一次（无线 CarPlay 会先连蓝牙再切 carAudio，两个通知算一次），冷却 30 秒。
- **后台保活**：进后台或在车机/蓝牙上断开时，放一段听不见的静音循环，让进程不被系统挂起。
- 被电话/短视频等打断后，中断结束时自动恢复保活。
- App 启动 / 回前台时的兜底播放由「打开 App 时」两个开关控制，默认关闭。

## 设置项

| 键 | 说明 | 默认 |
| --- | --- | --- |
| `CodaAutoPlay.autoPlayCarPlay` | CarPlay 接入自动播放 | 开 |
| `CodaAutoPlay.autoPlayBluetooth` | 蓝牙接入自动播放 | 开 |
| `CodaAutoPlay.bluetoothAnyDevice` | 所有蓝牙设备 / 仅白名单 | 所有设备 |
| `CodaAutoPlay.bluetoothWhitelist` | 白名单（设备名包含即命中） | 空 |
| `CodaAutoPlay.keepAlive` | 锁屏/后台保活 | 开 |
| `CodaAutoPlay.keepAliveMinutes` | 保活多久后自动停（0 = 不限制） | 60 |
| `CodaAutoPlay.startupAutoPlayCarOrBT` | 打开 App 时，车机/蓝牙上自动播放 | 关 |
| `CodaAutoPlay.startupAutoPlayAny` | 打开 App 时，任何输出都自动播放 | 关 |
| `CodaAutoPlay.settleDelay` | 接入后延迟秒数 | 1.5 |
| `CodaAutoPlay.cooldown` | 两次触发最小间隔 | 30 |

歌词开关沿用歌词模块自己的键。

日志：`Documents/CodaAutoPlay.log`

## 已知限制

- Coda 被上滑强退后无法被拉起，所有自动播放都依赖“进程还活着”。
- 自签会丢 CarPlay entitlement，Coda 不会出现在车机界面里，但“车机接入 → 手机端自动播”照常有效。
- 蓝牙模式选“所有设备”时，连蓝牙耳机也会触发。

## 构建

本地 macOS 或 Codemagic（`codemagic.yaml`）：

```bash
./build.sh            # 读 VERSION 文件
VERSION=1.7.0 ./build.sh
```

产物：`CodaAutoPlay-v<版本>.dylib`，编译 `CodaAutoPlay.m` + `CodaTweak.m`，`-DCAP_MERGED=1` 关闭插件自带入口，只保留「车载播放」这一个入口按钮。