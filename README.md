# Muse Switcher Lite

> macOS 极简原生 [Meta Muse](https://muse.ai) 多账号隔离客户端，基于 Swift + WebKit（~2.2 MB）。

## 功能特性

- **多账号硬隔离**：每个账号独占系统级 `WKWebsiteDataStore`、Cookie 与本地存储，互不串号。
- **清爽多号切换**：极简卡片列表、宽/窄轨侧边栏、标签筛选、置顶、拖拽排序与双号分屏对照。
- **独立代理与时区**：支持单账号 HTTP / SOCKS5 代理、出口 IP 与延迟测速、自定义时区及同出口 IP 提醒。
- **自动化**：
  - **工具权限自动审批**：自动处理权限弹窗与行内授权卡片，支持后台挂机运行；内置退出、支付、改密与隐私外发高危拦截。
  - **安全存储自动填充**：Muse 弹出第三方网站「安全存储」卡片时，在同账号隔离容器内自动填入预设账密（支持按域名覆盖）并提交，自动跳过历史旧卡片、验证码（OTP）与 Meta 登录页。
- **单号额度可选开关**：支持按需开启或关闭用量与重置倒计时显示；关闭后移除页面探测钩子，切换为零侵入纯切号模式。
- **实用工具**：头像状态指示与 macOS 系统通知、后台休眠释放内存、下载管理、AES-256-GCM 本地加密备份（`.musebackup`）与隐私锁 PIN。

## 安装与构建

环境要求：**macOS 14+**（Apple Silicon / Intel）、Xcode Command Line Tools（Swift 6）、Node.js 20+。

可直接前往 [Releases](https://github.com/NeoXue-ai/muse-switcher-lite/releases) 下载 `.dmg` 安装，或从源码构建：

```bash
git clone https://github.com/NeoXue-ai/muse-switcher-lite.git
cd muse-switcher-lite
npm install

npm test           # 运行单元测试
npm run build:app  # 构建 dist/Muse Switcher Lite.app
npm start          # 构建并启动
npm run build:dmg  # 打包 macOS DMG 镜像
```

> 首次打开未公证安装包如遇 macOS 安全提示，右键选择「打开」或运行 `xattr -cr "/Applications/Muse Switcher Lite.app"`。

## 隐私与安全

- 数据仅保存在本机 `~/Library/Application Support/MuseSwitcher`，配置文件采用 `0600` 权限。
- 无遥测、无云端同步、无内置自动更新请求。
- 安全存储账密仅注入 `muse.ai/connect/browser-credentials` 表单页，不接触主聊天页，也不写入脱敏诊断日志。

## License

[MIT](./LICENSE)
