# 网速小窗 NetSpeed

适配 iOS 17+（含 27.3.1）、iPhone 13 Pro Max 的实时网速 App。

## 功能
- App 内每秒刷新下载/上传速度、连接类型（Wi-Fi/蜂窝）、60 秒曲线、本次流量、峰值
- 画中画悬浮窗：默认细长条模式，一行半透明显示 ↓下载 ↑上传，拖到屏幕顶部贴状态栏用；App 内点按预览可切换细长条 / 详细 / 简洁三档
- 悬浮窗可拖动、双指缩放；细长条宽高比约 5.8:1（560×96 渲染），再扁会被系统画中画窗口钳制/留黑边
- 只用公开 API，读网卡流量计数差值，不联网、不收集数据

## 限制（免越狱）
- 状态栏里显示网速做不到，那需要越狱插件注入 SpringBoard
- 悬浮窗是画中画实现，系统设置里需允许画中画；锁屏后会暂停

## 打包未签名 IPA（不需要 Mac）
1. 把本目录推到你的 GitHub 仓库（公开仓库 Actions 免费）
2. 仓库 Actions 页运行 "Build unsigned IPA"，或 push 到 main 自动触发
3. 下载产物 NetSpeed-unsigned.ipa

## 安装
用 Sideloadly / AltStore / SideStore 以你的 Apple ID 签名安装。
免费 Apple ID 签名有效期 7 天，到期重签；付费开发者账号 1 年。
