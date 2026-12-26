# 环境、网络与 MCP

管理器和每个环境各自运行在单独进程。持久环境由 UUID 标识 WebKit 数据存储和文件锁，隐私环境使用临时存储。环境的启动页、机型、字体、时区和隐私能力仍由同一套 Runner 配置。

| 出站方式 | 数据路径 | 生命周期 |
| --- | --- | --- |
| 本机网络 | WebKit 系统网络设置 | 无辅助进程 |
| 容器网络 | 回环转发到所选网络临时实例的 SOCKS5 | Runner 持有管道，关闭或异常退出触发删除 |
| 独立代理 | WebKit 单个 SOCKS5 或 HTTP CONNECT | 用户配置或控制器会话分配 |

容器模式需要安装 Apple Container、devctl 和控制器的浏览器临时镜像。管理器从已部署网络读取选项，启动时再次校验。代理路径统一由 ProxyConfigurationBuilder 设置 allowFailover = false。缺失代理、旧版不兼容路径、容器启动失败或防绕过检查失败时禁止打开页面。只有用户显式选择本机网络才使用默认路由。

## 控制器接入

控制器按主体和设备配置派生独立的环境 UUID。首次连接创建持久环境，采用设备文件中的初始机型。客户端自动分配 `profile_ref` 时随机选择一次机型，已有环境重连只更新受管端点，保留名称、机型及其他用户设置。端点来自控制器指定的回环代理，独立于可编辑代理库。管理器禁止切换、修改、复制受管出站和脱离会话启动。断开后保留配置供编辑。

Worker 通过子进程专用管道使用 Playwright Python 的异步 BrowserContext、Page 和 Frame 通道。仅受管进程处理请求，普通窗口没有控制监听端口。通道采用四字节小端长度和 JSON 消息。页面操作仅在显式调用时执行，不安装常驻页面脚本。控制器负责 MCP 授权、文件交换和生命周期。

## 安装和运行

- 普通本机网络和独立代理环境只需安装 Safarier。保存代理时密码进入钥匙串。已有环境遇到不兼容的网络配置会停止启动，在环境编辑器重新选择出站并保存后恢复。
- 容器模式读取 Apple Container 已配置的网络。启动时由 `MCP_SERVER_PYTHON` 执行 `MCP_SERVER_ROOT/browser/scripts/safarier_network.py`。默认分别为 `~/miniforge3/envs/soft3.13/bin/python` 和 `~/github/windpro-org/multi-env-mcp-controller`。按控制器的浏览器镜像流程准备 `local/camoufox-history:latest` 和 devctl。语言重启沿用原管道。关闭窗口结束该环境进程时，辅助进程收到 EOF 并删除对应的临时容器。
- 控制器默认启动 `/Applications/Safarier.app/Contents/MacOS/Safarier`。可在部署时设置绝对路径 `SAFARIER_EXECUTABLE`。需要与普通管理器使用同一个工作区。两端若覆盖 `SAFARIER_HOME`，值必须一致。
- 在本机或容器的 MCP 客户端使用 `--safari ~/safari.json`。文件不存在时自动初始化。容器的 `use_local_network` 默认为 true，使用当前容器的 SOCKS5。false 和本机请求使用控制器项目配置中的固定 SOCKS5 代理，默认为 `127.0.0.1:6253`。两条路径均显示为独立代理，代理不可用时禁止直连。相同主体、设备 UUID 和环境引用会再次打开同一环境。

## 协议边界

通道匹配 Playwright Python 1.60 的异步 API 子集。支持页面列表、切换、关闭、新建标签、HTTP(S) 导航和历史、页面求值、CSS 选择器等待、点击、填写、基础按键、滚动、等待和 PNG/JPEG 截图。显式交互调用通过 WebKit DOM 执行。没有系统级可信输入、跨框架定位、网络空闲事件、文件上传下载或导出存储状态。跨文档导航依据 WKNavigation 回调确认，同文档导航同步地址和历史项。表达式和多语句脚本经 JavaScriptCore 语法检查后使用 WebKit 原生接口执行，页面无需启用动态求值。浏览器网络限制和系统服务例外见[代理验证](proxy-leaks.md)。

环境文件包含容器、受管端点或待重配状态时使用版本 3，避免旧客户端误用本机网络。移除旧路由前请保留配置备份。环境 UUID 只用于关联浏览器数据，控制器的授权和工作区锁决定当前会话是否可启动。

## 本机验证

先运行 `swift test`，再构建应用并使用 `python3 scripts/smoke-test-package.py Safarier.zip` 检查归档。准备控制器和 Playwright 后，可通过以下命令在临时工作区验证应用与 SDK 的交互，包含本地 SOCKS5 站点正常响应与停服场景。

```sh
export MCP_SERVER_ROOT="$HOME/github/windpro-org/multi-env-mcp-controller"
export SAFARIER_EXECUTABLE="/Applications/Safarier.app/Contents/MacOS/Safarier"
python -B scripts/verify-playwright.py
```
