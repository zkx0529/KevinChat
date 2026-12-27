# KevinChat

> **CAUTION / 注意**：本项目为个人自托管聊天工具，服务端需自行部署在自己的电脑上，并通过内网穿透（如 SakuraFrp）暴露到公网。请勿将服务端地址、账号密码、API Key 分享给他人；公网暴露的服务请使用强密码。

一个自托管的桌面 + 网页聊天软件：客户端（Windows）或浏览器输入网址即可登录，与服务端队列通信；服务端可接入 AI 助手（通过桥接轮询回复）或 DeepSeek API（Flash / Pro、思考强度、上下文长度、联网思考）。

## 功能

- 账号密码登录（密码全角/半角输入法不敏感），会话保持 30 天
- 文字、图片、文件双向发送；输入框 Ctrl+V 直接粘贴截图
- 文件下载到系统「下载」文件夹，已下载不重复下载
- 对方思考时三点气泡提示
- 左上角切换对话对象；DeepSeek 设置栏（模型/思考强度/上下文/联网思考）仅在 DeepSeek 模式显示
- 网页版：浏览器打开服务端地址即可使用，功能与桌面版一致
- 客户端启动自动检查 GitHub Releases 更新，有新版弹窗一键下载安装
- 单实例运行；服务端隐藏后台运行，占用极低（约 20–45MB 内存）

## 架构

```
客户端 / 网页版 ──HTTPS──> 内网穿透隧道 ──> 服务端 (Node, 端口 18787)
                                              ├─ 消息队列 (data/messages.json)
                                              ├─ DeepSeek API 直连回复
                                              └─ /bridge/* 供 AI 助手轮询回复
```

- 服务端：零依赖 Node.js，自签 HTTPS 证书（首次启动自动生成），密码 scrypt 哈希，登录限流，首次建号仅限本机回环。
- 客户端：Flutter Windows，服务器地址 + 账号 + 密码登录。

## 快速开始

1. 下载 Release 中的安装包（默认装到 `D:\KevinChat`）或免安装 zip。
2. 运行客户端，本机地址 `https://127.0.0.1:18787`，首次打开创建账号。
3. 需要外网访问：用 SakuraFrp 等内网穿透把本机 18787 端口（TCP）映射到公网，客户端/浏览器填 `https://<隧道地址>`（自签证书需点继续访问）。穿透软件的「自动 HTTPS」请保持关闭，TLS 由服务端端到端提供。
4. DeepSeek（可选）：把 `server/deepseek.example.json` 复制为 `server/deepseek.json` 并填入自己的 API Key，重启服务。

## 目录

- `client/` Flutter Windows 客户端源码
- `server/` Node 服务端（含 `web/` 网页版、`reset-password` 密码重置脚本）
- `installer.iss` Inno Setup 安装包脚本

## 安全说明

- `server/config.json`（账号哈希与桥接令牌）、`server/data/`（消息与文件）、`server/deepseek.json`（API Key）、证书私钥均不进仓库，见 `.gitignore`。
- 忘记密码：运行 `server/reset-password.bat` 在本机重置。

## License

MIT
