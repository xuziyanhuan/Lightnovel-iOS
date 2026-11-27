# 书（PureReader / Lightnovel-iOS）

一款原生 **Swift + UIKit + CoreText** 打造的极简 iOS 本地电子书与轻小说阅读器（App 桌面名称：**书**）。

## 核心特性

- **高性能 CoreText 原生排版**
  - 支持本地 **TXT**（UTF-8 / GB18030 / UTF-16 自动探测 + 大文件二进制索引缓存）与 **EPUB** 电子书导入。
  - 支持 5 种翻页模式：**仿真翻页**（带背面镜像）、**覆盖**、**平移**、**120Hz 丝滑上下滚动**、**无动画**。
  - 支持 9 套护眼/夜间主题（含跟随系统深色模式）、7 档行距、5 档边距、4 款中文字体、段首缩进与字符偏移锚点定位。
  - 支持全模式**左边缘侧滑返回**，调出阅读控制栏与设置面板时正文不变暗。
- **轻小说文库直连与离线阅读**
  - 内置浏览器直接登录与找书，直连解析目录与正文，支持抗流控冷却切换与单章重试。
  - **插图直接内嵌显示**：无论上下滚动还是翻页模式，高清轻小说插图直接在阅读页内展示，并支持点击全屏双指缩放与保存，共享本地磁盘缓存。
  - **增量缓存与断点续传**：离线缓存支持「**仅缓存文字（极速 · 防流控）**」与「**缓存文字 + 插图**」两种模式；中途失败或刷新目录后仅增量补全未缓存章节，书架清晰标记 `已缓存` / `文字已缓` / `已缓/总章`。
- **WebDAV 跨设备云同步（仅本地书）**
  - 支持自建 WebDAV / Alist / Nextcloud / 群晖 NAS / 坚果云等，按文件 SHA-256 指纹跨设备对齐本地 TXT / EPUB 原文件、阅读进度、书签与排版设置。
  - 轻小说文库书籍完全本地独立存储，与本地书分栏区分且不占用 WebDAV 同步空间。
  - WebDAV 密码仅保存于应用本地沙盒，卸载即自动清除。

## 环境与构建

- **系统要求**：iOS 15.0+（支持 iPhone / iPad）
- **开发环境**：Xcode 16+ / Swift 5.9+

### 运行核心单元测试
```bash
swift test
```

### 构建未签名 Release App
```bash
xcodebuild -project PureReader.xcodeproj \
  -scheme PureReader \
  -configuration Release \
  -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build
```

## 下载安装

前往 [Releases](../../releases) 下载最新未签名安装包 `shu.ipa`，使用自签工具（如 AltStore / SideStore / Sideloadly / TrollStore / 巨魔等）签名或直接安装即可。

> **免责声明**：本项目仅提供本地电子书排版与网页内容解析工具，不内置、不存储、不分发任何版权书籍或图片资源。请支持正版轻小说与电子书。
