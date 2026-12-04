# 🐯 虎渐渐抖音助手 · HuJianJian Douyin Helper (v1.0.1)

[![iOS](https://img.shields.io/badge/iOS-14.0%2B-blue.svg)](https://www.apple.com/ios/)
[![Platform](https://img.shields.io/badge/Package-Rootless%20%7C%20Sideload-F59E0B.svg)](#installation)
[![Release](https://img.shields.io/badge/Release-v1.0.1-F59E0B.svg)](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest)
[![License](https://img.shields.io/badge/License-MIT-lightgrey.svg)](#disclaimer)

**虎渐渐抖音助手 (HuJianJian Douyin Helper)** 是一款面向 iOS **抖音 40.6.0** 的开源全能增强插件，采用原创**温暖活力琥珀炭黑（Warm Amber Charcoal）**控制面板，100% 纯 Objective-C Runtime 编写（**零 `CydiaSubstrate` 依赖、0ms 异步冷启动、零全局网络劫持**），同时支持 **无根越狱（`.deb`）** 与 **免越狱自签侧载（`.dylib`）**。

👉 前往 **[Releases 最新版本](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest)** 直接下载成品 `.dylib` 与 `.deb`（当前为首个正式版 `v1.0.0`，后续每次迭代按 `v1.0.1`、`v1.0.2` 递增）。

---

## 八大实测核心模块（长按视频菜单 · 抖音设置 · 或任意界面三指双击）

> **v1.0.1 新增 · 长按视频快捷卡片**：刷视频时直接**长按视频画面**，在弹出菜单最上方（「推荐 / 转发到日常 / 合拍」上方）即可一键调用：**获取作品数据 / 无水印保存视频与图集 / 识别当前原声音乐 / AI 分析当前视频 / 打开虎渐渐助手**，无需常驻悬浮球也能一步直达。

### 1. 作品详细数据面板（播放 / 点赞 / 属地 / 主页链接）
纯按需弹出、零后台 Hook，可在视频右侧悬浮球菜单（**📊 作品详细数据**）或琥珀面板首页一键查看：
- **作者完整档案**：圆形高清头像（支持一键 **保存头像**）、昵称、抖音号、UID、secUID（点按复制）；
- **6 项核心数据**：播放量（优先读模型并自动调用抖音签名详情接口补全）、点赞量、评论量、收藏量、分享量、下载量；
- **详细元信息与链接**：获取时间、作品 ID、完整作品文案、发布属地、发布时间、**作品链接**与**作者主页链接**（支持单独点按复制或顶部一键 **📋 复制信息**）；
- **顶部一键「⬇ 下载原画」**：自动识别无水印高清视频或全量高清图集并直接保存到相册。

### 2. 播放与刷视频增强（40.6.0 实证精准适配）
所有开关独立可控，且内置 **40.6.0 运行时挂载状态自检**：
- **自动连播下一条**：直连抖音原生连播引擎（`AWEFeedIPhoneAutoPlayManager` / `AWEFeedModuleService`）并带循环播完兜底，打开评论/分享面板时自动暂停。
- **默认播放倍速**：支持 `1.0x / 1.25x / 1.5x / 2.0x` 自动起播生效（`AWEDPlayerSpeedController`），不干扰手动长按倍速，自动跳过直播间与图文。
- **首页沉浸全屏（透明底栏）**：透明化 `AWENormalModeTabBar` 背景/模糊层与进度条黑底，安全延伸竖屏视频画面至底栏后方，无布局死递归、可实时开关。
- **防双指误触缩放清屏**：拦截刷视频时的误触捏合缩放（`AFDPinchZoomEventTracker` + `PureModePageCollectionView`）。
- **首页推荐流智能过滤**：支持跳过商业广告/DOU+ 投流、直播间预览卡片、以及低赞视频（`500 / 1000 / 5000 / 10000` 赞可调），仅作用于首页推荐流 `AWEHotListDataController` 并带防空屏保底。

### 3. 私信防撤回与琥珀档案馆（零误伤正常私信版）
- **关闭时 0 挂载**：未开启开关前不碰 `TIMXOMessage` 一行代码；开启后采用先捕获原 `IMP` 再替换的无锁直连架构，严格原样透传所有正常私信，杜绝“请升级到最新版查看”。
- **原气泡保留 + 琥珀徽章 + 本地档案馆**：对方撤回时保留原聊天内容并在气泡右上角贴一枚 **「已防撤回」** 琥珀标签、顶部弹出简短提示，同时自动归档最近 100 条撤回记录（支持点按复制、左滑删除、一键清空）与挂载自检。

### 4. 无水印解析与保存
纯按需解析、零后台 Hook，可在视频右侧悬浮球菜单（**📥 无水印解析与保存**）或琥珀面板首页一键触发：
- **高清无水印视频**直存系统相册、**全量高清图集**批量保存、**原声音乐提取**（`.mp3` / `.m4a`）、**高清作者头像保存**、**文案复制**与**无追踪纯净链接复制**。

### 5. AI 视频分析助手
所有 AI 相关配置独立收口于 **AI 分析助手** 子面板：
- **三家大模型全系支持**：Google Gemini（原生视频流听口播 + OpenAI 兼容中转）、OpenAI GPT、DeepSeek（`deepseek-flash` 原生识图国内直连免 VPN + `deepseek-v4-pro` 深度总结）。
- **内置新手 API Key / 中转站配置指南**、在线拉取 `/models`、绕过 TTNet 的 15 秒连通性测试。
- **交互体验**：流光悬浮球（闲置自动贴边）、**右下角拖拽自由缩放并记忆尺寸**的毛玻璃结果卡片、Markdown 渲染、多轮追问、5 套提示词模板与最近 30 条本地历史笔记。

### 6. 关注僵尸 / 停更号清理
- 基于抖音原生 `AWEUserService` + `AWEUserFollowingManager` + `AWEConcernRelation`，自动识别登录账号，**自动排除互关好友、密友与特别关注**。
- 区分**已注销/封禁异常号**与**长期停更号**（90 / 180 / 365 天阈值，防置顶误判），支持随时停止与 **1.5–3.0 秒随机安全间隔** 批量取关。

### 7. “创作的原声”一键识曲
- 播放页悬浮球点击 **🎵 一键识曲** 触发，优先读抖音隐藏曲库，未命中时本地提取 PCM 声纹直连 **Shazam Discovery API（免系统权限，自签 IPA 完美可用）**，支持一键跳 **网易云音乐 / QQ 音乐 / Apple Music**。

### 8. “变身小丑”本机主页模拟
- **100% 抖音原生「我」界面渲染**，仅在本机展示层替换对方资料与作品列表（已补全作品播放量显示），绝不修改服务器真实数据；支持他人主页封面右上角 **`🤡 变身`** 一键触发，下拉刷新默认保持变身状态。

---

## Installation / 安装方式

### 免越狱自签侧载（`.dylib`）
1. 在 [**Releases 页面**](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest) 下载 **`HuJianJianDouyinHelper.dylib`**。
2. 使用 **轻松签（ESign）/ 全能签（GBox）/ SIGNFIX / TrollStore / Sideloadly** 将 `.dylib` 注入到干净的 **抖音 40.6.0 IPA** 后签名安装。
3. 打开抖音阅读一次性使用须知，进入 **抖音设置 → 虎渐渐抖音助手**（或任意页面 **三指双击**）即可按需开启功能。

### 无根越狱（`.deb`）
1. 在 [**Releases 页面**](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest) 下载 **`com.hujianjian.douyinhelper_1.0.1_iphoneos-arm64.deb`**。
2. 通过 **Sileo / Zebra** 直接安装即可。

---

## Disclaimer / 免责声明

本项目完全**免费开源**，仅供个人学习与技术交流使用，严禁任何形式的倒卖、二次收费或商业用途。请遵守相关平台服务协议与各 AI 服务商使用规范。
