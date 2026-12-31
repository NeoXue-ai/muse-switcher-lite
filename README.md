# Muse Switcher Lite

> macOS 极简原生 [Meta Muse](https://muse.ai) 多账号隔离切换器，基于 Swift + WebKit（~2.2 MB）。

基于 [lucaisgrowing/muse-switcher](https://github.com/lucaisgrowing/muse-switcher)（MIT）深度精简重构：砍掉群聊、手机互联、MCP 网关、生产线、用量看板、多端适配与内置更新等重度模块，只保留日常高频的 **多账号硬隔离秒切、独立代理/时区与自动化**。

---

## 功能一览

- **多账号硬隔离**：每个账号独占系统级 `WKWebsiteDataStore`、Cookie 与本地存储；无缝继承原版 `Muse Switcher` 已登录数据。
- **清爽多号管理**：两行极简卡片、悬停 `⋯` 菜单、宽/窄轨侧边栏、标签筛选、置顶、拖拽排序与双号分屏对照。
- **独立网络与时区**：单账号 HTTP / SOCKS5 代理、出口 IP / 延迟测速、自定义时区与同出口 IP 冲突提醒。
- **自动化中心**：
  - **工具权限自动审批**：自动处理权限弹窗与行内授权卡片，支持后台挂机运行；内置退出、支付、改密与隐私外发等高危底线拦截。
  - **安全存储自动填充**：Muse 新弹出第三方网站「安全存储」卡片时，在同账号隔离容器内自动填入预设账密（支持按域名覆盖）并提交；自动跳过历史旧卡片、验证码（OTP）与 Meta 登录页。
- **单号额度可选开关**：默认可看用量与重置倒计时；关闭后彻底移除 `TURBOPACK / fetch / WebSocket` 抓包钩子，退回零侵入纯切号模式。
- **轻量实用工具**：头像状态灯与 macOS 系统通知、后台休眠释放内存、下载管理、AES-256-GCM 加密备份（`.musebackup`，兼容原版）与隐私锁 PIN。

## 快捷键

| 快捷键 | 说明 |
| --- | --- |
| `⌘1` – `⌘0` / `⌥⌘1` – `⌥⌘0` | 切换至第 1 – 20 个账号 |
| `⌘[` / `⌘]` | 上一个 / 下一个账号 |
| `⌘⇧\` | 开启 / 退出双号分屏 |
| `⌘+` / `⌘-` / `⌘⇧0` | 放大 / 缩小 / 复位页面缩放 |
| `⌘,` | 打开 / 返回偏好设置 |

## 安装与构建

环境要求：**macOS 14+**（Apple Silicon / Intel）、Xcode Command Line Tools（Swift 6）、Node.js 20+。

也可直接从 [Releases](https://github.com/NeoXue-ai/muse-switcher-lite/releases) 下载 `.dmg` 安装，或本地源码构建：

```bash
git clone https://github.com/NeoXue-ai/muse-switcher-lite.git
cd muse-switcher-lite
npm install

npm test           # 运行单元测试
npm run build:app  # 构建 dist/Muse Switcher Lite.app
npm start          # 构建并启动
npm run build:dmg  # 打包 macOS DMG 镜像
```

> 首次打开未公证的本地构建包如遇 macOS 安全提示，右键点击应用选择「打开」或执行 `xattr -cr "/Applications/Muse Switcher Lite.app"`。

## 隐私与安全

- 数据目录位于 `~/Library/Application Support/MuseSwitcher`，配置文件以 `0600` 权限保存在本地。
- 无遥测、无云端同步、无应用内自动更新联网请求。
- 安全存储账密仅注入 `muse.ai/connect/browser-credentials` 表单页，不接触主聊天页，也不写入诊断日志。

## 致谢与协议

衍生自 [lucaisgrowing/muse-switcher](https://github.com/lucaisgrowing/muse-switcher)，遵循 [MIT License](./LICENSE)。
