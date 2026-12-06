开源轻量 PDF 阅读器调研
先说结论：有，而且 Rust 生态已经出现了几个值得关注的项目。不过，真正同时满足你这 6 项需求、又足够轻量的成熟项目并不多。

我会把调研重点放在三个方面：
1. 实际使用：能否替代 PDFgear，尤其是 macOS 上的性能和资源占用。
2. 功能完整度：重点检查自定义树状书签、PDF 原生批注、缩略图和格式转换，而不是只看项目介绍。
3. 源码参考价值：优先考虑 Rust、Go、Swift、C/C++ 实现，尤其是渲染内核与 UI 分离、能够复用到你自己的 MyGo 应用中的项目。
有一个容易忽略的区别：PDF 自带的目录（Outline）和用户自己建立的书签树不是一回事。你需要的是后者，最好能够自己创建文件夹、嵌套书签、拖动调整层级，并且持久化保存。

目前已经找到一个值得重点研究的纯 Rust 项目 PdfCraft，它明确支持嵌套书签、缩略图以及多种批注；另一个值得关注的是 C++/Qt 的 SweetPDF，不过它目前的 macOS 构建支持存在限制。

GitHub+2

一、最值得关注的项目
1. PdfCraft —— 最值得研究的纯 Rust 项目










技术栈：Rust + egui

平台：macOS、Windows、Linux、FreeBSD

UI：原生 egui 桌面界面，不依赖 Electron。

纯 Rust 应用，优先推荐研究

GitHub 源码与文档


它的架构比较有价值：将 PDF 解析、渲染、批注、页面组织、应用 UI 分成独立 Crate。
你的需求	支持情况
自定义树状书签	支持  可编辑、嵌套
高亮、下划线、删除线	支持
复制文字	支持
各种批注	支持  注释、形状、手绘、文本框
格式转换	部分支持  PDF 转图片、文本等；Office 转换较弱
缩略图	支持

它的模块划分值得关注：
Crate	职责
pdfcraft-cos	PDF 对象解析、修复、增量写入
pdfcraft-render	页面渲染、文本提取
pdfcraft-annot	高亮、下划线、删除线、批注
pdfcraft-organize	页面管理、书签、目录
pdfcraft-engine	文档会话、编辑、撤销、保存
pdfcraft-ui-egui	桌面 UI

需要注意它还不成熟。

项目自己在 2026 年 10 月的状态说明中标注为 Alpha：
- 983 份 PDF 测试文件中，963 份能够正常打开并渲染。
- 958 份通过打开、编辑、保存的往返测试。
- 页面渲染目前仍依赖 hayro，自己的渲染器还在开发。
- 尚无与成熟 PDF 阅读器的横向性能基准。
- Office 转换能力不足，恶意或损坏 PDF 的稳定性仍在加强。
  
  GitHub+1
我的评价： 如果你想学习如何使用 Rust 构建一套模块化 PDF 内核，这是目前最值得深入看的项目之一。不过我暂时不会把它当成已经成熟的 PDFgear 替代品。

2. SoloPDF —— 最值得实际试用的 macOS 候选










技术栈：Rust + Tauri 2 + Vue 3

安装包：项目公布的 macOS Universal DMG 约 24 MB。

UI 使用系统 WebView，不是 Electron。
功能匹配度很高
GitHub 源码与下载


这个项目有几个非常有意思的设计：
- 自定义树状书签编辑器，可以自动根据章节标题生成目录。
- 高亮、下划线、删除线、波浪线、便签、手绘、区域截图。
- 批注默认保存在 PDF 旁边的 Markdown 文件中。
- 可以把 Markdown 批注重新导出成带标准 PDF 批注的副本。
- 支持 PDF、EPUB、MOBI、CBZ、DjVu、TIFF 等格式。
- 支持 OCR、扫描件处理、PDF 页面处理。

GitHub
它还有一个值得注意的性能设计：采用虚拟滚动，而不是打开文档就把所有页面全部渲染出来。

项目声称，157 MB、1048 页的 PDF 冷启动约 1 秒。不过这是作者自己的测试数据，不是独立评测。

不足：
- 我没有在当前功能文档中找到明确的页面缩略图导航说明。
- PDF 阅读渲染使用 PDF.js，而不是纯 Rust 渲染器。
- 批注采用 Markdown sidecar 作为主要存储形式，需要导出才能得到标准 PDF 批注。
- 项目社区仍然比较小，目前只有 17 个 GitHub Stars。

GitHub
我的评价：如果你希望先找一个轻量、现代、支持 macOS 的应用试用，我会把 SoloPDF 放在第一批测试名单里。

3. Nib —— 值得关注的 Go 项目


技术栈：Go + PDF.js

Go 负责本地文档服务与处理，PDF.js 负责阅读界面。

单个 Go 程序即可启动，不需要 Docker。

GitHub 源码与文档


这个项目比较特别，它已经实现了一个完整的 PDF 文档编辑工作流。
你的需求	支持情况
自定义树状书签	支持  添加、修改、删除、缩进嵌套
高亮、下划线、删除线	部分支持  当前文档主要列出高亮、手绘和文本框
复制文字	支持
各种批注	支持  便签、手绘、文本等
格式转换	支持  Word、ODT、EPUB、HTML、Markdown、图片等
缩略图	支持  页面缩略图及页面管理

它的树状书签功能尤其值得研究：
- 可以为任意页面创建书签。
- 修改书签名称。
- 删除书签。
- 通过缩进将书签嵌套为章节、子章节。
- 将目录直接写入 PDF 的 Outline 结构。
格式转换也比较完整，可以将 PDF 导出成 DOCX、ODT、EPUB、HTML、Markdown、TXT、PPTX 等。Office 文档转 PDF 则可以使用 LibreOffice。需要注意，这些导出通常是重新组织文本，并不保证保留原 PDF 的页面布局。

GitHub+1

不足：

它不是传统意义上的原生桌面应用，而是 Go 本地服务加浏览器 UI。浏览器本身也会占用资源。

此外，项目目前只明确列出部分文字批注类型，并没有完整覆盖你需要的下划线、删除线。

我的评价：它是我目前找到的最值得研究的 Go PDF 应用之一，但不建议直接把它当成轻量原生阅读器。
4. Open PDF Studio —— 功能最完整，但不够轻量










技术栈：Rust / PDFium / 桌面 UI

主项目源码

Rust + Slint v3 重写版


主项目的功能覆盖非常全面：
- 完整的树状书签编辑器，可以创建、编辑、删除、展开和折叠。
- 高亮、下划线、删除线、手绘、便签、文本框、图形等。
- 页面缩略图、页面管理。
- PDF 导出 PNG/JPEG。
- 文本及表格导出 DOCX、ODT、XLSX。
- PDF/A、PDF/X 等处理。

GitHub+1
但是，它还有 CAD/DWG/DXF、工程测量、OCR、数字签名、多人审阅等大量功能。

因此我不认为它适合你的轻量阅读器定位，更适合当作功能和交互设计参考。

特别值得看的是它的 v3 重写版。
架构值得研究
v3 使用：
- Rust：业务逻辑和 PDF 引擎调度。
- Slint：原生 UI。
- PDFium：PDF 解析与页面渲染。
- 独立 Worker Thread：执行 PDF 操作，不阻塞 UI。
- Lazy Rendering：页面按需渲染。
- On-demand Thumbnails：缩略图按需生成。
它没有 Electron，也没有浏览器 WebView。

目前 v3 只有 8 次提交，只有基础阅读、标签页和缩略图功能，尚未达到主项目的功能水平。不过，它的架构非常符合轻量 PDF 阅读器的设计目标。

OpenAEC-Foundation/open-pdf-studio-v3 · GitHub


5. Skim —— 最值得直接安装体验的成熟项目










技术栈：Objective-C + Cocoa
原生 macOS
10.4 MB
1.7.20 版本 DMG 大小

官方网站与下载


Skim 虽然不是 Rust/Go 项目，但它非常值得作为性能基准。

它支持：
- PDF 目录、缩略图导航。
- 书签、文件夹书签、会话书签。
- 高亮和多种笔记批注。
- 复制文字。
- 笔记导出为文本。
- 全屏、双页、快照等阅读功能。
它的优点是原生 Cocoa，没有额外的 Chromium 运行时。最新版本 1.7.20 于 2026 年 11 月发布，项目仍在维护。

sourceforge.net+2

不足：
- 它不是完整的 PDF 格式转换工具。
- 书签管理与 PDF 内嵌 Outline 树的编辑不是完全相同的功能，需要实际检查其文件级书签行为。
- 批注的导出和跨阅读器兼容性需要单独验证。
评价：如果你现在就想换掉 PDFgear，我会优先试试 Skim。

6. PDFLite —— 极小的源码参考










技术栈：Swift + AppKit + PDFKit
约 700 KB
项目公布的 DMG 大小

GitHub 源码


这是一个非常小的原生 PDF 阅读器，主要功能是：
- 原生 PDF 阅读。
- 自动构建章节目录。
- 高亮、下划线、删除线。
- Markdown 批注。
- 标准 PDF Annotation 写回文件。
- 选区和批注列表双向定位。
它的一个设计很有意思：如果 PDF 自己没有目录，就通过字体大小、粗体、章节编号等信息推断目录树。

不过，它目前没有缩略图侧栏，也没有 OCR、用户自定义书签树和多标签页。

GitHub

我很推荐你阅读这个项目的源码。它的结构简单，尤其是：
- PDFViewController.swift
- OutlineBuilder.swift
- AnnotationStore.swift
- CommentViewController.swift
这些模块分别对应阅读、目录生成、批注持久化和批注列表。

二、Go / Rust PDF 内核：比完整阅读器更值得研究
这里有一个重要发现：Go 生态虽然缺少成熟的原生 PDF 阅读器，但已经有相当不错的 PDF 引擎绑定。

如果准备自己开发，不必从头实现 PDF 解析和渲染。
Go 方向
项目	主要用途	特点
go-pdfium	PDFium 引擎绑定	渲染、文本、缩略图、批注、书签
gomupdf	MuPDF 引擎绑定	渲染、文本、批注、目录读写、多格式
apple/pdfkit	macOS PDFKit 绑定	原生 PDFView、PDFOutline、PDFAnnotation
pdf_oxide	Rust PDF 内核及 Go 绑定	文本提取、格式转换、批注、PDF 处理

我重点推荐研究前两个。

go-pdfium
优先推荐
这是 Go 对 Google PDFium 的封装。

它提供：
- 单线程、多线程和子进程执行模式。
- PDF 页面渲染。
- 文本提取与搜索。
- 页面缩略图。
- PDF Annotation API。
- 页面编辑、链接和书签相关 API。
- Progressive Rendering。
它还支持 WebAssembly 后端。

项目使用 MIT License，社区成熟度比很多新兴 Go PDF 项目高。需要注意，它是 PDF 内核绑定，不是完整阅读器；书签 API 也不等于完整的自定义树状书签编辑器。

GitHub+1

gomupdf

这是 Go 对 MuPDF C 核心的封装。

它提供：
- PDF 页面渲染。
- 文本提取和搜索。
- PDF 目录读取与写入。
- Highlight、Underline、Strikeout。
- Sticky Notes、Free Text、Ink。
- PDF、XPS、EPUB、MOBI、SVG 等文档处理。
- 文档合并、插入文字和图片。
它的优势是阅读、渲染、写入和批注能够使用同一个内核。

但有两个问题：
1. 需要 CGo 和 MuPDF 原生库。
2. MuPDF 使用 AGPL-3.0 许可，需要认真考虑应用分发时的许可证义务。

GitHub+1
Rust 方向：PDF Oxide
PDF Oxide 是值得单独关注的 Rust PDF 库。










Rust 核心 + 多语言绑定

MIT / Apache-2.0

支持 Rust、Go、Python、JavaScript 等。


它的功能相当丰富：
- PDF → Markdown、HTML、纯文本。
- PDF → 图片。
- 读取 PDF 书签树。
- 读取多种 PDF 批注。
- 创建高亮、下划线、删除线、便签、印章等。
- 创建 PDF 和处理页面。
- Office 文档转换（可选功能）。
项目还提供 Go 绑定，底层 Rust 库可以静态链接进 Go 程序。

Rust+2

但有一个重要限制：

目前 Go 绑定对已有 PDF 的批注编辑能力不完整。 Go 可以读取批注，创建新 PDF 时也可以使用多种批注构建方法，但对已有文档的批注新增、修改和删除主要仍需要 Rust、Python 或 WASM 接口。Go 绑定的完整渲染功能还需要 CGo。

PDF Oxide Docs+1

所以我会把它列为值得研究的底层工具，而不是直接作为 Go 阅读器的完整解决方案。
三、一个可能比 Rust / Go 项目更好的选择：macOS PDFKit
如果你的主要目标是 macOS，我认为值得认真考虑直接使用苹果自带的 PDFKit。

它是系统提供的 PDF 框架，不需要额外捆绑 PDFium 或 MuPDF。

它已经提供了你需要的大部分基础能力：
API	对应功能
PDFView	PDF 阅读、缩放、滚动
PDFDocument	PDF 文档管理、保存
PDFOutline	树状目录和书签
PDFAnnotation	批注、标注
PDFSelection	文字选取和复制
PDFThumbnailView	页面缩略图
PDFMarkupType	高亮、下划线、删除线

这些 API 都有对应的原生接口。

Go Packages+1

Go 能不能调用 PDFKit？
可以，而且我找到了一个值得研究的项目：
tmc/apple：Go 调用 Apple Frameworks其中有一个独立模块：
github.com/tmc/apple/pdfkit它已经暴露了：
- PDFView
- PDFDocument
- PDFOutline
- PDFAnnotation
- PDFThumbnailView
- PDFSelection
不过，它目前仍是 v0.6.x 的非稳定版本，pkg.go.dev 也没有已知导入项目。因此更适合实验验证，而不是直接作为成熟依赖。

Go Packages

我的想法是：

如果只做 macOS 版本，可以让 PDFKit 负责 PDF 核心处理，Go 负责业务逻辑。

这样就不需要自己维护一个庞大的 PDF 渲染内核。

四、最终推荐排序
综合功能、性能潜力、技术栈、项目成熟度，我会这样选择：
排名	项目 / 技术	最适合的用途
1	PDFKit + Swift / Go	macOS 最小化原生阅读器
2	PdfCraft	研究完整 Rust PDF 阅读器
3	SoloPDF	现成应用试用，功能比较全面
4	Skim	直接替换 PDFgear，优先验证阅读体验
5	go-pdfium	Go 跨平台 PDF 渲染内核
6	Nib	学习 Go PDF 应用的整体实现

如果只看纯 Rust 桌面项目： PdfCraft 最值得研究。

如果只看 Go： Nib 是值得研究的完整应用，go-pdfium 则更适合拿来做自己的渲染内核。

如果只看 macOS 性能和体积： 我会优先考虑 PDFKit，而不是强行使用跨平台 PDF 引擎。
五、如果自己开发，我建议这样设计
考虑到你之前提过想使用 Go + MyGo 开发自己的桌面 PDF 阅读器，我认为可以把上面这些项目的优点组合起来，而不是直接照搬某个完整应用。
推荐的整体架构
MyGo UI

原生窗口、侧边栏、工具栏、书签树、批注面板


PDF Engine

PDFKit / PDFium / MuPDF

解析、渲染、文字提取、缩略图


Document Editor

Go / Rust

书签树、批注、保存、撤销




Conversion Worker

PDF → PNG / JPEG / TXT / HTML / DOCX

独立处理，不阻塞阅读主线程


这里有几个特别重要的设计：
1. 按需渲染：只渲染当前可见页面及附近页面，不能打开 PDF 就把所有页面全部转成图片。
2. 缩略图缓存：异步生成缩略图，使用 LRU 缓存，限制内存占用。
3. 独立渲染线程：PDF 解析和渲染不能阻塞 UI。
4. 标准 PDF 批注：高亮、下划线、删除线都写入 PDF 原生 Annotation，而不是只画在 UI 上。
5. 书签树持久化：优先写入 PDF 的 Outline 结构，让其他阅读器也能读取。
6. 转换独立化：PDF 转 Word 这类耗时任务不要放在阅读内核中。
Open PDF Studio v3 的 Worker Thread、Lazy Rendering 和按需缩略图就是值得参考的实现。

OpenAEC-Foundation/open-pdf-studio-v3 · GitHub+1

另外，格式转换需要特别区分：PDF 转图片、文本、HTML 相对容易；PDF 转 Word 涉及复杂的布局重建，无法保证原版式。不要为了这个功能让整个阅读器依赖一套很重的转换系统。

六、我的实际建议
我认为目前最值得做的是先进行一次小规模验证，而不是立即选择一个项目作为最终方案。
第一轮：验证现成应用
0 / 4 已测试

0%



[ ] Skim

验证 macOS 原生阅读性能


[ ] SoloPDF

验证现代 PDF 应用的功能完整度


[ ] PdfCraft

验证 Rust 原生渲染和批注能力


[ ] Nib

研究 Go PDF 应用的实现



第二轮统一使用三种 PDF 测试：
- 1000 页以上的普通文字 PDF。
- 大量图片组成的扫描 PDF。
- 大量矢量图形的技术文档 PDF。
重点测量打开速度、连续滚动是否卡顿、缩略图生成速度、内存占用，以及批注保存速度。

最终我的倾向是：如果你想做一个真正轻量的 macOS PDF 阅读器，不要从一个大而全的 PDF 编辑器开始改造。

用 PDFKit 或 PDFium 做内核，自己实现书签树、批注管理和缩略图侧栏，可能反而是更短、更可控的路线。

我可以进一步帮你把这套方案细化成一份 Go + MyGo 的 PDF 阅读器开发蓝图，包括内核选型、可复用仓库、模块边界和具体开发顺序。