# TapWakeAutoUnlock

轻点唤醒（Tap to Wake）后，FaceID 识别成功自动解锁进入桌面；侧边电源键唤醒不自动解锁（FaceID 正常识别但停在锁屏，必须上滑）。抬起唤醒、通知唤醒保持原生逻辑。

支持 iOS 15.5 / arm64e / Dopamine + roothide。GitHub Actions 编译，产出 rootless 与 roothide 两种 deb。

## 功能

- 唤醒源判断（最高优先级）：只有轻点唤醒才走整套自动解锁
- FaceID 识别成功后才执行解锁，不提前调用，避免黑屏/无限 respring
- 延时自动解锁：识别成功后再等待设定时长（0.3~7s，默认 0.3s，推荐 0.5~2s）
- 振动反馈、失败自动重试、面容失败转密码
- 新通知 / 手电筒 / 媒体 / 闹钟 时禁用

## 设置

设置 ▸ Tweaks ▸ 轻点唤醒自动解锁

| 项目 | 默认 | 说明 |
|---|---|---|
| 启用自动解锁（总开关） | 开 | |
| 启用振动反馈 | 关 | |
| 失败自动重试 | 关 | |
| 面容失败转密码 | 关 | |
| 新通知时禁用 | 关 | |
| 手电筒时禁用 | 关 | |
| 有媒体时禁用 | 关 | |
| 有闹钟时禁用 | 关 | |
| 延时 | 0.3s | 0.3~7s |
| 高级：源值/事件值 | 见下 | 一般不用改 |

## 实现要点

```text
进程：SpringBoard（Filter: com.apple.springboard）
hook 1: SBBacklightController -turnOnScreenFullyWithBacklightSource:(long long)
        → 判断本次唤醒源是否 TapToWake（source == TapWakeSource，默认 7）
hook 2: SBLockScreenBiometricAuthenticationCoordinator -biometricResource:observeEvent:(long long)
        → event == MatchEvent(1) 且是 TapToWake 时，延时后执行解锁
hook 3: SBLockScreenManager -lockUIFromSource:(long long)
        → 锁屏时清理状态，防止跨次唤醒残留
解锁：SBLockScreenManager -unlockUIFromSource:withOptions:（回退 startUIUnlockFromSource:）
```

### 需要实测校准的值

设备实际 source/event 数值可能因 iOS 版本而异。所有值都做成偏好可调，装一次抓日志即可确认：

```text
/var/mobile/Library/Preferences/com.jdev.taptounlock.diag.plist
```

或 syslog：

```bash
# 用 iOS MCP get_syslog 过滤 SpringBoard，关键字 [TapWake]
```

日志会打印每次唤醒的 `source=`、每次 FaceID 的 `event=`。若自动解锁不生效：
1. 锁屏 → 轻点唤醒 → 看日志里 `wake source=X`
2. 把 X 填进「轻点唤醒源值」
3. 看 FaceID 成功时 `bio event=Y`，把 Y 填进「FaceID成功事件值」

## 构建

push 到 main 自动触发。CI 在 macos-latest 上装 Theos + SDK，编译 arm64/arm64e，rootless 打包后转 roothide 布局（Architecture: iphoneos-arm64e）。产物发布到 tag `latest`。

## 安装

roothide / Dopamine 用：

```
https://github.com/mycolor401/TapWakeAutoUnlock/releases/download/latest/com.jdev.taptounlock_1.0.0-roothide_iphoneos-arm64e.deb
```

用 Sileo 安装（MCP install_app 在 roothide 下无效）。装完 respring SpringBoard 加载 dylib。
