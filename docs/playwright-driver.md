# 受管网页操作与验收

[控制器接入](networks-and-mcp.md)仍使用系统 WebKit 和原有 WKWebView、Profile、Runner、管理器及代理配置。PlaywrightDriver 实现控制器需要的 Playwright 通道子集。普通浏览器没有此通道。

## 接入

1. 使用配套的 Safarier 和 MCP 控制器。控制器安装 Playwright Python 1.60.0 与 MCP SDK，通过继承管道启动受管进程。两端在 initialize 中核对协议第 2 版。升级时应排空旧会话，更新两端后启动新会话。回滚时也应配套回滚。
2. Worker 从已安装 SDK 取得选择器和存储序列化代码，移除两个常驻监听初始化调用，随初始化帧一次传给驱动。应用无需下载浏览器或额外 JS 文件。选择器和快照只在显式操作期间使用独立内容世界。没有新增 WKUserScript 或系统级输入投递。SDK 版本或生成代码布局不符时停止接入。
3. 用客户端申请 `--safari ~/safari.json`，检查 `tools/list`。有初始标签时，先记录其 ID，再用 `new_page` 建立本次任务页。操作结束按 ID 关闭和复查。切换 MCP 目标不等同于激活桌面窗口。显式关闭最后一页允许返回空列表并重新建页。关闭管道结束受管进程。

## 行为与边界

| MCP 工具 | 实现与注意事项 |
| --- | --- |
| list_pages、select_page、new_page、close_page | Page、主 Frame 和稳定会话 ID。默认直接关页。run_before_unload 使用可取消的 beforeunload 事件，取消后保留页面，请复查列表。系统原生退出对话框与完整 unload 序列未模拟。 |
| navigate、go_back、go_forward | 限 HTTP(S)。跟随 WebKit 的提交、完成和失败回调。已提交的文档若在加载完成前由脚本跳转，默认等待接替的主文档。历史恢复可复用该历史项的响应。新文档提交时清除原加载状态，转为附件下载时保留当前文档的状态。状态文本采用常用 HTTP 标准短语。仅换到新 URL 片段时，核对当前文档地址后通过 WebKit 的 location.assign 执行页内导航，保留页面状态。上一次导航若在 commit 就返回，页内跳转仍按此次指定的阶段等待原文档。重复访问含相同片段的完整 URL 会重新载入。同文档跳转和空历史可无响应。domcontentloaded 使用 readyState，networkidle 以加载结束后 500 ms 内无新资源完成来估计，可能漏掉未完成的异步请求。业务完成应另查页面证据。 |
| click、type、press_key | 选择器使用 SDK 查询，支持 CSS、文本、角色、严格匹配。默认检查可操作性，按实际裁剪区域定位，区分滚动容器与脱离文档流的弹窗、菜单，等待坐标稳定并核对命中。按钮或链接内的文字和装饰按所属控件核对命中。常规点击在移动后复查目标，悬停导致移位时重新定位，按下后不重放。鼠标和按键只送到目标视图。分步移动或延迟输入期间关闭页面会中止操作。受管右键和 Control 点击触发网页菜单事件，自动收起原生菜单。普通文本和可编辑区以原生 input 事件确认一次编辑。可编辑区若取消原生 beforeinput 并自行更新，须观察到该区域的文本或子节点发生变动，再核对可见文本或清空结果。核对时忽略零宽空格并折叠连续空白。选择器命中的唯一子节点被重建时，可核对同一编辑宿主。编辑器拒绝变更或多段中的局部目标被整体替换时，操作可能超时。清空时删除已选内容，已空的编辑器保留占位换行。格式型控件使用 SDK 的 fill。控件可能截断或格式化内容，提交前应核对最终值。富文本内部的选择器仅替换命中的范围，编辑事件由外层宿主确认。press_key 对不可聚焦的选择器尝试聚焦后发送按键，焦点可能仍在原控件。支持常用美式键、修饰键及导航键，输入法、系统快捷键和完整按键序列存在差异。 |
| mouse_move | 受管 Safari 扩展，对应 page.mouse.move(x, y, steps=1)。x、y 为视口左上角起算的 CSS 像素。每页独立保存指针位置，移动时仅向该视图发送原生事件，不点击、不滚动、不移动桌面指针。steps 为 1 到 1000 的整数。系统可能合并高频移动事件。 |
| scroll | 沿用 page.mouse.wheel(delta_x, delta_y)。两个位移必填，在当前页的指针位置发送一次滚轮。系统像素事件取整，滚动异步生效。嵌套容器先用 mouse_move 定位，等悬停布局稳定后检查命中，再单独调用 scroll 并复查 scrollTop。两次调用之间不要切页或插入其他指针操作。 |
| evaluate、wait_for_selector、wait | 显式表达式在页面环境执行，可传递 JSON 参数。查询返回会话内引用或空值。引用仅用于标识结果。等待单位为毫秒。 |
| screenshot | 内联 PNG/JPEG、裁剪、缩放、遮罩、临时样式和动画选项。普通截图的 clip 按当前视口定位，完整页按文档定位。完整页按视口分块，每块滚动后重新查询遮罩并按当前可见范围绘制。遮罩向外覆盖一个输出像素以消除采样混色。采样前后遮罩位置变化时返回失败。结束时恢复原滚动位置并移除临时样式。最多 3200 万输出像素。滚动会触发页面监听、懒加载，固定区域可能重复。透明度受 WebKit 及网页自身背景影响。 |
| storage_state | 读取此上下文的 Cookie 和本次受管会话已提交的 HTTP(S) 顶层来源。只在同一数据存储中加载本地空白 HTML，核对来源后读取 localStorage 及可选 IndexedDB，未保留活动页面也可读。第三方分区与子帧不在此范围。导出可能包含登录信息，按敏感数据处理。 |
| upload、download | 文件路径经控制器私有槽。上传选择器可指向文件控件或关联的 label。路径上传使用原生文件选择回调，捕获 change 事件确认交付。控件清空或移除后仍可延迟读取会话副本。FilePayload 和清空使用 SDK 的文件输入操作。暂存副本累计上限 512 MiB，退出时清除。下载按页订阅，未提交文档的新弹窗可将附件交给发起页。WKDownload 完成后才交付。单文件最多 256 MiB。内联请求受 16 MiB 帧限制。 |

当前范围不包含跨源 frame 定位、路由拦截、追踪、完整 ElementHandle 或官方补丁版 WebKit 的全部事件。以上工具覆盖按可重复测试中的行为计，不能推导出全部可选参数、系统版本或真实网站均等价。

## 本机副屏回归

在接有独立副屏的 macOS 桌面上，使用安装了 Playwright 1.60.0、MCP SDK、httpx 和 Pillow 的 Python 运行以下命令。环境变量仅用于这次回归，不写入 Profile。

```sh
export SAFARIER_TEST_DISPLAY=secondary
export MCP_SERVER_ROOT="$HOME/github/windpro-org/multi-env-mcp-controller"
export SAFARIER_EXECUTABLE="$PWD/.build/debug/Safarier"
swift build --product Safarier
swift test --filter PlaywrightDriverTests
python -B scripts/verify-playwright.py
python -B scripts/verify-managed-tools.py
```

`secondary` 选用菜单栏主屏以外的第一块显示器，缺少副屏、断开或窗口越界时停止。受管测试窗口显示前在目标屏幕内定位，不激活应用，也不接收桌面鼠标。标准错误中的 `[playwright-test] secondary=true active=false` 可供核对。联调时，在启动隔离的 Gateway 或独立 Safari supervisor 前设置同一变量。不要在日常会话中长期导出该变量。

两份 Python 回归脚本默认使用 `auto`，多屏优先选择副屏，单屏时允许在唯一屏幕后台运行。要求严格限于副屏时使用上述 `secondary` 命令。其它 Swift 窗口测试不属于 PlaywrightDriver，不受此选项控制。完整 `swift test` 可在独立桌面或 macOS CI 运行。日常受管会话选中新页时保持宿主窗口在后台，普通非受管窗口维持原有行为。

第一组脚本检查 SDK、关页后释放句柄、定位元素的裁剪与悬停、输入中途关页、历史、片段跳转与重复载入、弹窗、连续下载订阅、地区与代理停服。第二组在临时 UUID、回环 SOCKS5 与两个本地站点上通过真实 Worker 调用 MCP。覆盖独立任务页、出口停止分支、连续重定向、可访问名称和遮挡、原生悬停、保持另一标签打开时的独立指针与后台滚动、悬停后移位或遮挡、内层裁剪和双向滚动、网页菜单、编辑器格式化、自管编辑器重复填入和多段重绘、拒绝输入、取消关页、单次提交、回答未完成及到底、隐藏文件控件重置后延迟读取、直接和弹窗下载字节、非零初始滚动下长页、裁剪与固定及吸顶元素的遮罩像素、两来源各两个数据库、关页后离线采集和空上下文复用。使用合成数据和缩短的等待，不需要登录或定时任务。
