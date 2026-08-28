# Orbit Token 计数气泡

Windows 桌面上的一个常驻小气泡，显示你自己的 token 用量接口今日的用量和花费。
纯 PowerShell + WinForms，没有任何运行时依赖 —— 系统自带的 PowerShell 就能跑。

![状态](https://img.shields.io/badge/platform-Windows-blue) ![状态](https://img.shields.io/badge/runtime-PowerShell%205.1-blue)

## 它长什么样

```
┌──────────────────────────────────────┐
│ TOKEN  今日                        ● │
│                        ╭───────────╮ │
│  382.3298M tok         │  ¥254.18  │ │
│  ▁▃▂▅▃▁▂▄▃▁▄▂▃▁  ← 火焰 ╰───────────╯ │
│  最新 69.5690K tok · 18:11           │
└──────────────────────────────────────┘
```

- **常驻置顶**，无任务栏图标，可拖动，位置自动记忆
- **连续爬升的计数器**：数字不是每 15 秒跳一次，而是把整个轮询间隔铺满匀速爬升，看起来像在实时燃烧
- **燃烧动画**：数字底下烧着一排火苗，火星往上飘。火势强弱直接由**实时烧 token 的速率**决定 —— 烧得猛就火光冲天，闲着就完全熄灭
- **花费徽章**：金额变动时闪一下粉色
- 右键菜单：立即刷新 / 打开控制台 / 配置 Token / 退出

## 安装

1. 把仓库里的文件放到 `%USERPROFILE%\.orbit-token-widget\`

   > `widget.ps1` 用 `$PSScriptRoot` 定位同目录文件，放别处也能跑；
   > 但两个 `.vbs` 在找不到 `widget.ps1` 时会回退到上面这个固定路径。

2. **配置接口地址**（必须，否则跑不通）：

   ```powershell
   [Environment]::SetEnvironmentVariable('ORBIT_WIDGET_BASE_URL', 'https://你的实例域名', 'User')
   ```

   > 不设的话默认是占位地址 `https://token-api.example.com`。
   > 设完要重开一次资源管理器或重新登录，环境变量才对新进程生效。

3. 双击 `launch_hidden.vbs` 启动（无控制台窗口）

4. 首次运行会弹出「配置 Token」对话框，点「打开浏览器并自动获取」，
   在打开的窗口里登录即可，脚本会通过 CDP 直接读走 `refresh_token`，不用手动复制

5. 开机自启：把 `launch_hidden.vbs` 的快捷方式丢进 `shell:startup`

## 后端需要提供的接口

以 `ORBIT_WIDGET_BASE_URL` 为 `{BASE}`：

| 方法 | 路径 | 用途 |
|---|---|---|
| `POST` | `{BASE}/api/v1/auth/refresh` | 轮换 `refresh_token`，换取 `access_token` |
| `GET` | `{BASE}/api/v1/usage/stats?start_date=&end_date=` | 当日累计用量与花费 |
| `GET` | `{BASE}/api/v1/usage?page_size=1&page=1` | 最近一条用量记录（用于「最新」那行和火势速率） |
| — | `{BASE}/dashboard` | 控制台页面，右键菜单和自动取 token 都开这个 |

自动获取 token 靠读 `{BASE}` 这个 origin 下 localStorage 里的 `refresh_token`。

## 文件说明

| 文件 | 作用 |
|---|---|
| `widget.ps1` | 主程序：UI、动画、鉴权、轮询，全在这一个文件里 |
| `launch_hidden.vbs` | 无控制台窗口启动 |
| `restart_hidden.vbs` | 先杀掉已有实例再启动（适合做桌面快捷方式） |
| `shoot_widget.ps1` | 调试用：按 PID 截取气泡窗口的截图 |

## 运行时生成的文件

这些都在 `.gitignore` 里，不会进仓库：

| 文件 | 说明 |
|---|---|
| `auth.dat` | 登录凭据。用 DPAPI 按当前 Windows 用户加密，**换机器或换用户解不开**，新环境重新登录即可 |
| `position.json` | 气泡位置 |
| `widget.log` | 日志 |
| `browser-profile/` | 自动获取 Token 时用的独立浏览器配置目录 |

## 几个实现上的坑

- **两个 `.vbs` 必须保持纯 ASCII**。VBScript 按 ANSI 读取 `.vbs`，混入中文会直接编译报错，所以那两个文件里的注释是英文的。
- **`refresh_token` 是一次性的**：验证一次就消耗掉，服务端会换发新的。所以每次都保存服务端返回的那一对，而不是保存你手上那个；配置对话框打开期间后台刷新定时器也会暂停，避免两边抢着轮换把链条弄断。
- **火焰是自绘的，不是控件叠出来的**。火星必须能飘到数字*前面*，而 WinForms 的透明背景只会画出**父容器**的内容、不会画出兄弟控件的，所以一个浮在火焰面板上的 `Label` 只会显示一片纸色。改成一个 `Paint` 处理器同时画字和火就绕开了这个限制。
- **30fps 下 PowerShell 的解释开销是真实成本**。第一版每帧现算渐变画笔、每根火苗现 `New-Object` 一个画刷、索引还包了层函数调用，跑到了单核 24%。把画刷预烘焙成查找表、渐变按热度量化后缓存、把函数调用内联掉之后降到 2.7%。
- **火焰锚在字形基线上，不是文本框底边**。文本框带着这些数字用不到的下沉空间，锚在底边会让火苗浮在数字下方，看起来像条彩色下划线。

## License

MIT
