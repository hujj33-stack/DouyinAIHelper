<div align="center">

# 虎渐渐抖音助手 · HuJianJianDouyinHelper

**基于 DYYY 开源 · 免费开源 · 适配抖音 `40.6.0` · 纯 Objective-C Runtime 编写 · 零 `CydiaSubstrate` 依赖**

支持 **非越狱自签 / 巨魔（TrollStore）注入 `.dylib`** 与 **Rootless 越狱安装 `.deb`**

[![Latest Release](https://img.shields.io/github/v/release/hujj33-stack/DouyinAIHelper?color=F59E0B&label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC)](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/hujj33-stack/DouyinAIHelper/total?color=10B981&label=%E6%80%BB%E4%B8%8B%E8%BD%BD)](https://github.com/hujj33-stack/DouyinAIHelper/releases)
[![Stars](https://img.shields.io/github/stars/hujj33-stack/DouyinAIHelper?color=FBBF24&label=Stars)](https://github.com/hujj33-stack/DouyinAIHelper/stargazers)
![Douyin](https://img.shields.io/badge/%E9%80%82%E9%85%8D%E6%8A%96%E9%9F%B3-40.6.0-111827)
![Zero Substrate](https://img.shields.io/badge/CydiaSubstrate-%E9%9B%B6%E4%BE%9D%E8%B5%96-F59E0B)

👉 **[立即前往 Releases 下载最新 `.dylib` / `.deb`](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest)** 👈

*如果觉得插件好用，欢迎点一下页面右上角 **☆ Star** 支持持续更新维护！*

</div>

---

## ✨ 八大核心功能一览

| 功能模块 | 核心能力 |
| :--- | :--- |
| **📊 作品数据** | 一键弹出温暖琥珀信息卡片：作者头像（支持保存）、昵称、抖音号、UID、secUID、作品 ID、完整文案、发布属地、发布时间、播放/点赞/评论/收藏/分享/下载量、作品链接与主页链接；支持在「**解析接口**」填入自定义外部解析 URL 与可选 **API Key** 查询精确播放量 |
| **📥 无水印保存** | 实时流式进度显示（`MB / %`），自动区分无水印高清视频与多图图集、背景原声、高清头像并一键存入系统相册，带保存完成提示与震动反馈 |
| **🛡️ 消息防撤回** | 关闭时 **0 挂载**绝不触碰私信类；开启后严格原样透传全部正常私信，对方撤回时保留原聊天内容、在气泡旁实时显示高对比度琥珀「**已防撤回**」标签、弹出顶部提示并本地归档最近 100 条撤回记录 |
| **⚡ 播放增强** | 抖音 `40.6.0` 实证精准适配：自动连播下一条、默认播放倍速（`1.25x ~ 2.0x`，不干扰长按倍速）、首页沉浸全屏（透明底栏）、防双指误触缩放清屏、首页推荐流自动过滤广告/投流/直播间/低赞视频（附运行时挂载自检） |
| **✨ AI 助手** | 支持 **Gemini / GPT / DeepSeek** 官方 Key 与第三方中转站，支持单模型、双模型接力、多模型并行对比，一键生成视频学习笔记、爆款脚本与多轮追问（卡片支持拖拽缩放与历史笔记保存） |
| **🧹 关注清理** | 原生识别当前登录账号，自动排除互关与密友，筛选已注销/封禁及长期停更号（90/180/365 天），内置随机安全间隔批量取关 |
| **🎵 一键识曲** | 自动读取抖音曲库或本地提取声纹直连原生 Shazam 识曲（自签免额外权限可用），支持一键跳转网易云音乐 / QQ 音乐 / Apple Music |
| **🤡 小丑模式** | 需完成 10 秒阅读 + 逐字手输免责确认语句后解锁；仅在本机原生「我」主页渲染模拟目标资料与完整分页作品，绝不污染他人主页与真实账号，恢复后总开关保持开启 |

---

## ⚡ 三大快捷入口（关闭悬浮球也能用）

1. **长按视频快捷菜单（推荐）**：刷视频时直接长按视频画面，在系统菜单最上方即可一键点选：**作品数据** / **无水印保存** / **一键识曲** / **AI 分析** / **打开助手**。
2. **抖音系统设置入口**：`我 → 右上角菜单 → 设置 → 虎渐渐抖音助手`。
3. **全局手势呼出**：在抖音任意界面 **三指双击** 即可随时弹出控制面板。

---

## 📦 安装教程

请先前往 **[Latest Release 页面](https://github.com/hujj33-stack/DouyinAIHelper/releases/latest)** 下载对应版本的产物：

### 方式一：非越狱自签 / 巨魔（TrollStore）安装（推荐）
1. 下载 **`HuJianJianDouyinHelper.dylib`**（已内置完整 ARM64 签名，**零 `CydiaSubstrate` 依赖**，不会闪退）。
2. 使用 **全能签（SIGNFIX）/ 轻松签（ESign）/ GBox / 巨魔注入工具**，将 `HuJianJianDouyinHelper.dylib` 注入抖音 **`40.6.0`** 砸壳 IPA 后签名或直接安装即可。

### 方式二：Rootless 越狱安装
1. 下载 **`com.hujianjian.douyinhelper_x.x.x_iphoneos-arm64.deb`**。
2. 使用 Sileo / Zebra / Filza 安装后重启抖音生效。

---

## 🔧 外部作品解析接口配置（可选）

抖音官方手机端不向非作者下发作品播放量。如需查看非本人作品的精确播放量，可在主面板 **「解析接口」** 或作品卡片底部填入任意第三方/自建解析接口：
- **接口 URL**：如 `https://example.com/api?url=`，也支持占位符 `{url}`、`{aweme_id}`、`{key}` / `{api_key}`；
- **API Key（可选）**：如接口需要鉴权，填入后插件将自动附带 `Authorization: Bearer <Key>` 与 `X-API-Key` 请求头；
- 留空则仅使用本地原生数据，不影响其他全部字段展示与无水印下载。

---

## 🗂️ 版本更新记录

- **`v1.0.2`**：深度修复小丑模式（恢复不关开关、严格隔离他人主页与按钮重叠、完整分页加载目标全部作品、补齐播放量与吸顶昵称）、修复消息防撤回气泡旁琥珀标签、修复长按视频菜单二次弹出与无水印保存卡进度条、作品数据新增自定义解析接口与 API Key、新增小丑模式 10 秒阅读 + 手输免责门禁、统一精简全插件功能命名并内置「更新日志」。
- **`v1.0.1`**：新增视频长按菜单顶部快捷卡片，全面升级内置「使用说明」。
- **`v1.0.0`**：全新温暖琥珀炭黑控制面板，集齐八大核心功能，零 `CydiaSubstrate` 依赖、0ms 异步冷启动。

> 更多细节可在插件内 **「更新日志」** 与 **[GitHub Releases](https://github.com/hujj33-stack/DouyinAIHelper/releases)** 查看。

---

## ⚠️ 免责声明与开源致谢

1. **开源声明与致谢**：本项目基于 **DYYY** 开源项目进行开发与功能拓展，完全免费、开源，仅供 iOS 开发技术交流与个人学习研究，严禁用于任何商业售卖、倒卖或违法违规用途。向 DYYY 开源作者及社区贡献者致谢！
2. 插件所有配置、防撤回归档、AI 笔记及界面模拟均仅在本地设备生效，不收集、不上传任何用户隐私数据；「小丑模式」仅作用于本机界面展示层，严禁利用截图或录屏冒充他人身份或从事任何欺骗行为。
3. 使用本项目所产生的一切风险与后果均由使用者本人自行承担，开发者不承担任何法律及连带责任。

---

## 💬 反馈与支持

- 遇到适配问题或有新功能想法？欢迎提交 **[Issues](https://github.com/hujj33-stack/DouyinAIHelper/issues)**！
- 觉得项目对你有帮助，欢迎点一个免费的 **⭐️ Star**，或者点击右上角 **Watch → Releases** 第一时间获取新版本推送！
