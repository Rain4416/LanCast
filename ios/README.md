# LanCast iPhone / iPad 1.1.7 预览版

接收端连接 LanCast 的收听链接，使用 Mac 下发的音频和播放时间戳。它定期校时并平滑修正偏差，短时断线后会尝试重连，恢复后跟随当前广播进度。出声补偿可在接收端以 1 ms 为单位调整，正值让该设备晚出声。

## 安装调试版

1. 从 [GitHub 发布页](https://github.com/Rain4416/LanCast/releases/tag/v0.3.10-preview.1) 下载 iPhone / iPad 源码 ZIP 并解压，用 Xcode 打开 `LanCastReceiver.xcodeproj`。
2. 在 Signing & Capabilities 选择自己的签名团队。连接运行 iOS/iPadOS 17 或更新版本的设备，选中设备后点击运行。
3. 让 Mac 和接收设备加入同一局域网。在 Mac 开始广播，把显示的收听链接粘贴到接收端，点「开始收听」并允许本地网络访问。

使用 Xcode 免费的 Personal Team 安装时，签名有效期为 7 天，到期后可用 Xcode 重新签名安装。

加入房间后，App 内可看专辑封面和滚动歌词，配色随封面变化。总音量与网页和 Mac 共用。Mac 开启「连接音乐 App」后可读取曲目信息，开启遥控后可切歌、暂停和拖动进度。可在右上角的「连接与同步」调整出声时间。后台收听使用原生播放器。

## 验证

在 Mac 上可测试共用的时钟和缓冲代码。回环脚本在动态端口启动 LanCast 测试音，结束时关闭测试实例。

```sh
xcrun swiftc -O Timeline.swift Receiver.swift ReceiverCheck.swift -o receiver-check
./receiver-check
node loopback-check.cjs /Applications/LanCast.app/Contents/MacOS/LanCast
node loopback-check.cjs /Applications/LanCast.app/Contents/MacOS/LanCast --play
```

真机测试使用内置扬声器。固定 Mac、接收设备和录音位置，以同一录音时钟比较两个输出。记录锁屏前、刚锁屏以及锁屏后第 1、5、10 分钟的偏差和断音次数，并记录输出设备与共同缓冲设置。用双通道录音可将两只麦克风分别放在各扬声器旁。初步实验目标为 95% 测点在 2 ms 内、最大偏差在 5 ms 内，并连续 10 分钟无断音。测完 iPhone 后用 iPad 重复，再扩大设备组合。

1.1.2 已在 iPhone 真机验证正常加入房间，以及广播不可用时返回连接页。iPad 真机已验证可安装和启动。iPad 实际出声及长时间锁屏的同步偏差仍待验证。
