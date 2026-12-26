# LanCast Android 0.2.3 预览版

安卓原生收听端，连接正在广播的 LanCast Mac。支持 Android 8.0 及以上、系统媒体通知和 ±200 毫秒的手动补偿。正值会让手机晚一点出声，点当前补偿值归零。

## 开始收听

1. 从 [GitHub 发布页](https://github.com/Rain4416/LanCast/releases/tag/v0.3.10-preview.1) 下载 Android APK 并安装。安卓可能会请你允许打开 APK 的文件管理器或浏览器安装应用。
2. 让手机和 Mac 连同一个 Wi-Fi，在 Mac 的 LanCast 选择「测试音」并开始广播。在二维码下方选数字 IP 地址，复制完整收听链接。
3. 在安卓 LanCast 中粘贴链接，点「开始收听」。能听见间隔的测试音后，可以在 Mac 切换到「系统声音」。

加入房间后，App 内可看专辑封面和滚动歌词，配色随封面变化。「总音量」会影响整个广播。Mac 开启「连接音乐 App」后可读取曲目信息，开启遥控后可切歌、暂停和拖动进度。可在「连接与同步」中调整出声时间。收听只使用局域网。

如果播放器加载失败，App 会回到连接页。确认 Mac 正在广播后，点「重新加载播放器」。

0.2.2 修复了先开始播放、后完成初次校时时，收到音频却持续静音的问题。已有 0.2.1 可以直接覆盖安装。

## 构建

安装 JDK 17、Android SDK Platform 35 和 Build Tools 35.0.1。设置 `JAVA_HOME` 和 `ANDROID_HOME` 后运行 `bash build.sh`。输出为 `build/LanCast-Android.apk`。预览签名密钥默认保存在本地 `build/local-preview.p12`，更新 APK 时应继续使用同一把密钥。

`check/ReceiverCheck.java` 在桌面 Java 环境检查链接、PCM 时间戳和丢包后的静音，也可传入 Mac 版 LanCast 可执行文件路径来验证现有广播。APK 的安装、锁屏和实际扬声器同步还需要安卓真机验证。
