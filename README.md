# TapWakeAutoUnlock

轻点唤醒（Tap to Wake）后，FaceID 识别成功自动解锁进入桌面，不用上滑。

侧边电源键唤醒不会自动解锁（FaceID 照常识别，但仍停在锁屏，必须上滑）。抬起唤醒保持原生逻辑。

适配 iPhone 13 Pro Max / iOS 15.5 / arm64e / Dopamine + roothide，由 GitHub Actions 云端编译。

## 设置

设置 ▸ Tweaks ▸ 轻点唤醒自动解锁

| 项目 | 默认 | 说明 |
|---|---|---|
| 启用自动解锁（总开关） | 开 | |
| 启用振动反馈 | 关 | 解锁成功瞬间振动一次 |
| 失败自动重试 | 关 | 识别失败后自动重新扫描，最多 3 次 |
| 面容失败转密码 | 关 | 识别失败直接弹密码 |
| 新通知时禁用 | 关 | 锁屏上有通知时不自动解锁 |
| 手电筒时禁用 | 关 | 手电筒亮着时不自动解锁 |
| 有媒体时禁用 | 关 | 正在播放时不自动解锁 |
| 有闹钟时禁用 | 关 | 状态栏有闹钟图标时不自动解锁 |
| 延时 | 0.3s | 识别成功后再等待 0.3~7s |
| 高级：源值 / 事件值 | 见下 | 全部为本机实测值，一般不用改 |

改动 1 秒内生效，不需要 respring。

## 安装

```text
https://github.com/mycolor401/TapWakeAutoUnlock/releases/download/latest/com.jdev.taptounlock_1.3.0-roothide_iphoneos-arm64e.deb
```

用 Sileo 安装，装完 respring（MCP install_app 在 roothide 下无效）。

`*-roothide_iphoneos-arm64e.deb` 用于 roothide / Dopamine；`*_iphoneos-arm64.deb` 用于标准 rootless（`/var/jb`）。

## 实测值（iPhone 13 Pro Max / iOS 15.5）

| 项目 | 值 | 编码 / 依据 |
|---|---|---|
| 轻点唤醒 backlight source | **20** | 三次轻点唤醒全部为 20 |
| 侧边电源键 source | **3** | 用它排除电源键 |
| FaceID 成功 event | **4** | 只出现在成功序列 |
| FaceID 失败 event | **21** | 失败序列稳定出现、成功序列从不出现（启发式，非官方枚举） |
| `turnOnScreenFullyWithBacklightSource:` | `q` | `v24@0:8q16` |
| `biometricResource:observeEvent:` | `@` + `Q` | `v32@0:8@16Q24`，event 是 unsigned long long |
| `unlockUIFromSource:withOptions:` | `i` + `@`，返回 `B` | `B28@0:8i16@20` |

## 实现要点

```text
进程：SpringBoard（Filter: com.apple.springboard，Mode = Any）

%ctor 不做任何实质工作，只 dispatch_after 3 秒到主队列，
之后逐个用 runtime 核验方法签名，匹配才 %init(对应 %group)，
不匹配就跳过并写日志。加载期绝不碰私有类单例。

hook 1  SBBacklightController -turnOnScreenFullyWithBacklightSource:(long long)
        记录唤醒源；source == 20 才认为本次是轻点唤醒
hook 2  SBLockScreenBiometricAuthenticationCoordinator
        -biometricResource:observeEvent:(unsigned long long)
        event == 4（成功）才延时调用解锁；event == 21（失败）走重试/转密码
hook 3  SBUIFlashlightController 的开关方法
        该类没有 sharedInstance，所以自己记 torch 开/关状态

解锁    SBLockScreenManager -unlockUIFromSource:(int)withOptions:(id)
        （15.5 上 startUIUnlockFromSource: 不存在）

通知    扫视图树找 NCNotificationListCell
闹钟    扫视图树找状态栏闹钟图标视图
媒体    SBMediaController -isPlaying
```

诊断日志（走 cfprefsd，SpringBoard 沙盒内可靠）：

```text
/var/mobile/Library/Preferences/com.jdev.taptounlock.diag.plist
```

## 已知局限

- **手电筒状态是插件自己记的**：`SBUIFlashlightController` 没有 `sharedInstance`，只能靠 hook 开关方法维护状态。若加载插件时手电筒已经亮着，要开关一次才准确。
- **失败标记 event=21 是启发式**：来自 3 次失败样本，不是 Apple 官方枚举。若出现「没失败也重试」，把「失败自动重试 / 面容失败转密码」关掉即可，其余功能不受影响。
- **通知与闹钟靠类名匹配视图**：日志会打印实际命中的类名，iOS 版本变化可能需要收紧。
- 仅在 iPhone 13 Pro Max / iOS 15.5 实测过，其它机型或系统的 source / event 值需重新校准（高级项可直接改）。

## 构建

push 到 main 自动触发。CI 在 macos-latest 上装 Theos + SDK，编译 arm64 + arm64e，rootless 打包后转 roothide 布局（`Architecture: iphoneos-arm64e`），发布到固定 tag `latest`，并清理该 tag 下的旧版本资产。构建失败时才把日志传到 tag `debug`。

## 版本记录

- **1.3.0** 四个禁用条件全部落地：手电筒改为 hook 开关方法自记状态、通知与闹钟改为视图树扫描；`FailEvent` 默认改为实测 21 并启用重试/转密码；解锁入口签名核验收紧
- **1.2.0** 解锁改用实测签名 `B28@0:8i16@20`（返回 BOOL、source 为 int），此前按 `(void, long long, id)` 核验会主动跳过导致不解锁；能力探测细分失败原因
- **1.1.0** 全面改用实测值（tap=20、match=4、event 为 unsigned long long），延后初始化 + 签名核验
- **1.0.2** 加载期不再碰私有类单例，hook 改为 `%group` + 类存在性检查，诊断改走 cfprefsd
- **1.0.1** 修编译错误（objc_msgSend 强转、枚举名、协议未继承 NSObject）
- **1.0.0** 初版
