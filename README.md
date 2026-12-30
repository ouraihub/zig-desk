# Zig Desk

开始开发前请先阅读 [`AGENTS.md`](AGENTS.md)；其中说明 Windows shell 选择、本地 zig-kit 同步和打包命令。


## 笔记

点顶部「＋」，再选择「笔记」进入笔记库。左侧可以新建文件或文件夹、按文件名升降序排列、筛选收藏，以及按文件名搜索。文件夹建在笔记库中；已打开或保存的 Markdown 文件会加入列表，原文件不会被移动。每条笔记右侧的星标可设置或取消收藏，已保存笔记的收藏会保留到下次启动。

笔记一次打开一份文档，默认进入所见即所得。用底部 `</>` 切换源码；切换、关闭有未保存的更改时会先确认。检测到原文件在外部被修改时可另存为。

右键点击笔记可从正文生成名称、修改笔记库显示名、用系统默认应用打开已保存的文件、收藏、导出 Markdown 副本或删除。删除已保存的笔记只移除笔记库条目，不会删除原文件。

## 对话工具

启用生图后，每次回答最多生成两次，图片保存成功后才继续。打开网络搜索时，Responses 与 Messages 使用模型原生搜索；Chat Completions 允许模型调用一次默认搜索服务，查询词会发给该服务，摘要与来源会回传聊天模型。请先在搜索设置中配置服务。关闭搜索不会发送主动检索请求。中断后仅恢复已保存内容，不自动再次调用付费服务。

## 对话附件

在输入框按 Ctrl+V 可添加剪贴板中的 PNG（单张最大 4 MiB）。有纯文本时优先粘贴文字；只提供位图的应用请改用「上传图片附件」。粘贴只加入草稿，不自动发送。

## Windows 打包

安装 Zig 0.17.1。默认从 GitHub 获取 `build.zig.zon` 锁定的 ZigUI 和 Zig Kit 提交；本地联调可显式设置 `DEV_LOCAL_KIT=1` 使用 `../zig-kit`，开发包缓存与正式包隔离。聊天选路和输入预算由 `zigui_model_provider` 解析，`zigui_agent` 通过 `zigui_ai` 调度模型和已启用的工具。Desk 管理 SQLite、Windows 密钥、历史与图片保存。Kit 仍提供设置、模型探测、专用生图、主动搜索和界面等能力。


```bat
scripts\build-app.bat

```

脚本运行 ReleaseSafe 测试和离屏冒烟，将 `zig-desk.exe`、`zig-desk-platform-probe.exe` 和许可证安装到 `dist\`。

| 清理模式 | 打包成功后的操作 |
| --- | --- |
| `light`（默认） | 回收本项目 `.zig-cache\` |
| `none` | 保留缓存和中间产物 |
| `full` | 额外清理已知的中间 EXE 和 PDB |

原生依赖缓存位于 Desk 的 `.zig-cache\curl`，清理后下次打包会重建。清理可单独运行 `scripts\clean.bat [none|light|full]`，默认 `full`。CI 可设置 `CI=true` 关闭暂停，或通过 `ZIG_EXE` 指定 Zig 的绝对路径。
