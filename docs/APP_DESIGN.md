# EhViewer iOS —— App 层设计

所有非 UI 逻辑在 `EhKit`（见 `PORTING.md`）。本文件规定 App 层（`App/Sources/`）的结构与交互。
交互按 iOS 习惯重新设计，不照搬 Android 的抽屉/FAB/Scene 栈。

## 技术基线
- SwiftUI（iOS 17+），状态用 Observation（`@Observable`、`@Environment(Type.self)`、`@Bindable`）。不要用 Combine 的 `ObservableObject`，除非 EhKit 的类型本身是。
- 阅读器、需要高性能的大列表细节可用 UIKit（`UIViewControllerRepresentable`）。
- 图片：Nuke / NukeUI（`LazyImage`），统一使用 `AppImagePipeline.shared`（自定义 DataLoader 走 `EhHTTPClient`，以支持域前置、Cookie、Referer）。
- 文案：中文直接写在 `Text("…")` 中（开发语言 zh-Hans，之后由 Xcode 抽取 String Catalog）。
- 构建验证：在 Mac 上运行 `scripts/build-sim.sh`（xcodegen + xcodebuild 模拟器编译，输出错误摘要）。

## 目录
```
App/Sources/
  EhViewerApp.swift          @main，注入 AppModel
  Core/                      AppModel（组合根）、Router、AppImagePipeline、Haptics、Formatters、扩展
  Components/                复用视图：GalleryRow、GalleryGridCell、CategoryBadge、RatingView、TagChip、ThumbnailImage、EmptyStateView、ErrorView、LoadMoreFooter …
  Features/
    Browse/                  画廊列表（首页/搜索/热门/订阅/上传者/标签/图片搜索结果）、搜索与高级搜索、快速搜索
    TopList/                 排行榜
    Favorites/               云端收藏（10 个收藏夹）+ 本地收藏
    Detail/                  画廊详情、标签、评论、预览缩略图、种子、归档、评分、收藏对话框、新版本
    Reader/                  阅读器（UIKit）及设置面板
    Downloads/               下载列表、标签管理、导入
    History/                 历史
    Account/                 登录（账号密码 / Cookie / 网页）、个人主页额度、My Tags / Watched、uconfig（WKWebView）
    News/                    E-Hentai News
    Settings/                设置各分组、过滤器、黑名单、hosts、网络、隐私、高级、关于
    Transfer/                Wi-Fi 互传（扫码 / 显示二维码）
    Security/                应用锁（Face ID / 密码）、隐私遮罩
```

## 导航（iPhone）
`TabView` 五个标签：
1. **浏览**：`NavigationStack`，根视图为画廊列表。导航栏标题处是一个菜单（`Menu`）切换数据源：首页 / 订阅（Watched）/ 热门 / 排行榜 / News。右上角：列表↔网格切换、快速搜索。顶部 `.searchable`，带标签翻译建议（`TagTranslation.suggest`）与搜索历史；搜索范围（关键词/上传者/标签）用 search scopes；高级搜索与分类筛选通过工具栏按钮弹出 sheet。
2. **收藏**：顶部 `Picker` 切换收藏夹（全部 / 0–9 / 本地），显示每个收藏夹数量；支持搜索收藏、多选移动/删除。
3. **下载**：按标签分组（顶部标签筛选 Menu），行内进度条与速度；左滑 删除/暂停，右滑 开始；多选批量；右上角 "+" 导入（zip / 文件夹 / Android 下载目录）。
4. **历史**。点击行直接继续阅读，点击封面进入详情（与下载列表一致）。相册和压缩包按下载编号打开。可见行异步读取进度，遵循“显示阅读进度”设置。支持左滑删除和按日期清除。
5. **我的**：账号卡片（头像、昵称、额度 HomeDetail、重置额度）、My Tags、站点切换（E/EX）、设置入口、Wi-Fi 互传、关于。

iPad：同一套 TabView（iOS 18 起可 `.tabViewStyle(.sidebarAdaptable)`，用 `if #available` 包裹）。详情页在宽屏下用两栏布局（左封面+信息，右标签+预览）。

路由：`enum Route: Hashable`（`.gallery(GalleryInfo)`、`.galleryURL(gid, token)`、`.list(ListUrlBuilder)`、`.comments(GalleryDetail)`、`.previews(GalleryDetail)`、`.torrents(...)`、`.uploader(String)`、`.tag(String)` …），各 `NavigationStack` 用 `.navigationDestination(for: Route.self)`，由 `RouteDestination` 统一构造视图。阅读器用 `.fullScreenCover`。
程序化跳转用 `@Environment(\.navigate)`（追加到标签页持有的 path，标签页在 NavigationStack 上调用 `.navigate(appendingTo: $path)`）。页面内不要再用 `navigationDestination(item:)`：与 path 混用时，之后经 path 压入的页面会被 item 方式打开的页面盖住。
外部链接：`onOpenURL` 处理 `ehviewer://` 与 e-hentai/exhentai 链接（`EhUrlOpener` 路由判断），剪贴板检测画廊链接时弹提示条。

## 交互调整（相对 Android）
- 侧边抽屉 → TabView + 标题菜单；悬浮按钮 → 导航栏按钮。
- 长按画廊 → `contextMenu`（下载、收藏、复制链接、分享、加入本地收藏、按上传者搜索、预览大图（context menu preview））。
- 下拉刷新 `.refreshable`；分页为无限滚动（滚到底自动加载下一页，支持跳页 Menu：输入页码/日期跳转 seek）。
- 对话框 → `confirmationDialog` / `sheet`（带 `presentationDetents`）。
- Toast → 顶部轻提示（自定义 `ToastCenter`）。
- 详情页 tag 点击 → 菜单（搜索此标签 / 复制 / 投票(up/down) / 查看定义 / 加入过滤器 / 关注）。
- 阅读器：轻点中间呼出/隐藏工具栏；左右边缘点击翻页（方向按阅读方向）；双击缩放、捏合缩放；底部滑块跳页（带缩略图气泡）；工具栏：阅读方向、缩放模式、亮度、保存到相册、分享、刷新当前页、原图、自动翻页；支持键盘/音量键翻页（音量键用 `AVAudioSession` 观察 outputVolume，可选）。纵向条漫模式用连续滚动的 `UICollectionView`。
- iPad 阅读器的“横屏双页阅读”默认关闭。开启后，横向翻页且横屏窗口宽度达到 700 pt 时按双页布局。每页可独立缩放，按整屏翻页。奇数尾页留半屏空白。旋转、分屏和跳页都保留当前页。外接键盘可用方向键、空格、Shift + 空格和 Page Up / Page Down 翻页，Home / End 跳到首尾。
- 应用锁：应用锁、后台隐私遮罩（不透明）与轻提示位于顶层覆盖窗口（`Core/OverlayWindow.swift`），覆盖所有 sheet 与全屏阅读器；返回前台按宽限时间要求 Face ID / 设备密码（`LocalAuthentication`）。Android 的图案锁不移植。

## 后台与系统集成
- 下载（`Core/BackgroundDownloads.swift`）：
  - iOS 26+ 在开始下载或即将离开 App 时提交 `BGContinuedProcessingTask`（标识 `<Bundle ID>.continuedDownload.<UUID>`）。实时活动进度圈和下载页总览每秒共用同一个队列进度。已完成页和并发页已接收的字节比例计入进度。图片长度未知时仅计入已完成的页。画廊入队时保留已知页数，未知时暂按 30 页估算。每个归档按 50 页加权。追加任务、校正页数或重试时重新计算比例，允许百分比下降。系统进度总量固定，最后一个单位留到任务结束时上报。
  - 实时活动显示当前进度和本轮成功、失败项数。系统结束实时活动时，先将标题更新为暂停或结束。没有实时活动时，在有限后台时间或 `BGProcessingTask` 续传期间每 5 秒检查进度。内容变化时静默更新同一条通知，显示本轮统计、页数、等待数量和归档状态。回到前台或实时活动接管时清除静默进度。
  - 画廊和归档共用一个下载批次。按画廊编号记录最后一次结果，重试时移除旧结果。队列空闲且归档已结束导入后，后台只提醒一次。静默进度与最终汇总共用 `download-all`，由 `kind` 区分。新一轮下载开始时清理旧汇总和旧版逐本成功通知。配额耗尽和系统暂停仍单独提醒。首次开始下载时请求通知权限。
  - 下载通知由 `DownloadNotifier` 接收默认点开操作，兼容旧版通知标识。系统实时活动通过 `NSUserActivityTypeLiveActivity` 接入。当前只有下载使用实时活动。两个入口都先在 `Router` 记录请求。场景活跃且应用解锁后，根视图收起弹窗、关闭阅读器并回到下载列表。普通唤醒和划掉通知保留原页面。
  - 普通下载默认连续 12 秒无新数据时取消本次图片请求，手动指定超时时沿用指定值。先下载后续页再补慢页。最后一张缺图超时且还有其他画廊时，当前画廊可以移到队尾一次。下载管理器在内存中保留换节点参数和重试次数。再次轮到该画廊时，先检查本地图片，再对同一站点、同一页的缺图接续重试。手动停止或退出进程后清除这些参数。阅读模式单独加载时不使用此超时策略。
  - 进入后台保存队列，提前登记需联网的 `BGProcessingTask`（标识 `<Bundle ID>.download`）。没有持续处理任务时申请有限的后台时间。时间耗尽时暂停，待系统允许续跑或回到前台时恢复。持续任务延迟获批时也会恢复。手动停止的任务不自动恢复。
  - 下载诊断 `Library/Caches/download.log` 记录页码、请求耗时、接收字节、错误类型、网络状态和后台任务交接。避免写入标题、地址和响应正文。
- 文件：下载目录支持在「设置 › 下载 / 隐私与安全」中切换“在‘文件’中隐藏下载”。全新安装默认存于 `Application Support/download`（“文件”App 不可见并排除 iCloud 备份）；升级自旧版已有 `Documents/download` 时保持可见并在下载页顶部提供一键 APFS 瞬时迁入私有存储。导入用 `.fileImporter`（含 zip / cbz / 文件夹 / Android 下载目录）。
- “恢复下载项”与导入操作按缺文件、冲突、失败、新增、已补齐和已存在分组显示明细。单项可从下载菜单进入“检查文件与重新关联”。核对画廊编号、令牌及已落盘的有效页码，多个候选目录不给出自动选择。外部文件先复制到临时目录，登记失败时清除副本。普通本地相册或压缩包无法自动核对内容，需用户确认来源。
- 启动时在后台一次读取目录映射和一级目录，复用索引补齐封面和伴生文件。扫描不请求站点图片。
- 元数据与 CBZ 导出：画廊目录常驻 `ComicInfo.xml`（`<Tags>` 保留原始英文带命名空间，`<Summary>` 另存中文标签汇总）、`eh-metadata.json`（含英文分组 `tags` 与中文 `tagsZh` / `tagsZhList`）与封面 `.thumb`（对应 Android `ThumbDataContainer`，仅保存实际封面并经 `EhDataLoader` 读写穿透）；下载页支持单本分享或批量流式导出无压缩（STORE）`.cbz`（默认 `[作者] 标题.cbz`，可按下载标签分目录直出到“文件”/SMB NAS/外接盘）；导回含元数据的 `.cbz` 自动离线还原为原生下载项与 `Gallery_Tags`。
- 分享：`ShareLink`。

## 组合根 AppModel（`Core/AppModel.swift`）
`@MainActor @Observable final class AppModel`，App 启动时创建，持有：
`settings: EhSettings`、`database: EhDatabase`、`cookieStore: EhCookieStore`、`http: EhHTTPClient`、`api: EhAPI`、`downloads: DownloadManager`、`tagTranslation: TagTranslation?`、`filter: EhFilter`、`account`（登录状态、昵称、头像）、`site: EhSite`（与 settings 同步）、`toast: ToastCenter`、`lock: AppLockModel`。
设置变化影响网络时调用 `applyNetworkSettings()` 生成新的 `EhNetworkConfig`。
各 Feature 的 ViewModel 都是 `@Observable` 类，从 `AppModel` 取依赖，不直接创建网络/数据库对象。

## 交互规范（HIG 审查后的约定）
- 轻提示只用于"结果在界面上看不到"的操作（复制、错误、后台完成）；界面已有状态变化时改用触感反馈（`.sensoryFeedback` / `Haptics`）。sheet 内的错误就地呈现（`.alert` 或 footer）。
- 可点的行用 `Button(.plain)` / `NavigationLink`，不用 `onTapGesture`；触控区 ≥ 44pt；不写死字号；图标按钮有 `accessibilityLabel`；选中态加 `.isSelected`。
- 只有不可撤销且有代价的操作才确认（删除文件、消耗 GP）；`confirmationDialog` 标题简短、说明放 `message`；菜单中破坏性项放末尾 Section。
- 系统权限（通知、相册、相机、本地网络）在用户首次触发相关功能时请求，被拒后提供"前往设置"。
- 标签栏绑定 `model.router.tabSelection`。跨标签跳转用 `model.router.selectedTab` 或 `model.showDownloads()`。页面跳转用 `model.router.pendingRoute`。
- 列表页（画廊列表、下载、收藏、历史）的搜索栏在列表顶部，下滑时随导航栏收起（`.navigationBarDrawer(displayMode: .automatic)`，见 `Components/ListSearch.swift`）；导航栏另有搜索按钮（`ListSearchButton`），翻到多深都能一点打开搜索栏修改搜索词。没有用 iOS 26 的 `searchToolbarBehavior(.minimize)`：在标签栏 App 中点展开后的关闭按钮无法退出搜索（iOS 27.2 实测，最小示例可复现）。
- 浏览、收藏、下载和历史共用 `Components/SubmittedSearch.swift`（`SubmittedSearchState` + `.submittedSearch`）：
  - 提交后收起搜索框，让导航栏按钮恢复显示；搜索框保留当前条件对应的搜索词。标签、上传者页使用站点搜索语法，如 `female:"big breasts$"`，获得焦点时光标在末尾，可直接追加条件。
  - 搜索栏随滚动收起后，在导航栏下方显示单行摘要。左侧显示“搜索”和已提交的搜索词，长词省略中间部分。右侧显示结果数，站点未提供总数时显示已加载条数。本地列表显示匹配数。使用辅助功能大字号时优先显示搜索词，旁白仍可读出完整搜索词和结果数。
  - iOS 26 起用 `safeAreaBar`，旧系统用 `safeAreaInset`。iOS 18 起，搜索框收起后再滚过约一行，摘要用 0.2 秒淡入。向上翻回首行时淡出。iOS 17 提交后常驻。编辑或清空搜索时隐藏摘要。
  - 取消编辑恢复已提交的搜索词。清空搜索框后取消则清除文本搜索，保留画廊列表的分类和高级筛选。
  - 建议面板由列表自己绘制（`BrowseSearchSuggestions`），不用系统的 `.searchSuggestions`，因为系统面板中点按任何一行都会直接提交。点搜索历史直接搜索；点标签建议只替换输入末尾的关键字、不提交（同 Android），便于组合多个标签。
- 下载列表：
  - 点击行阅读，点击封面进入详情（与 Android 一致）。
  - 搜索：编辑中实时筛选，提交后保留。语法与站点相同（`LocalGallerySearch`），匹配标题、上传者、下载标签与画廊标签。
  - 搜索在输入停顿 80 毫秒后交给 `DownloadSearch`。缓存规范化后的搜索字段，字段或标签变化时重新生成。文件大小在需要显示或排序时分批统计，每批最多 64 项。
  - 标签存于 `Gallery_Tags`：打开详情页时写入，缺少的用 gdata 补齐（`DownloadTagIndex`）。标签建议只列出下载中出现过的标签。

## 离线集成测试

`scripts/test-app.sh` 使用 `project-tests.yml` 生成独立测试宿主。测试只使用临时目录、内存数据库和离线传输。设置 `SIM_FAMILY=iPad` 可运行平板用例。常规安装与发布使用 `project.yml`。

`.github/workflows/tests.yml` 在 Linux 和 macOS 上运行 EhKit 测试，在 macOS 上构建 App 并测试 iPhone、iPad 模拟器。联网 UI 测试仍需手动运行。
