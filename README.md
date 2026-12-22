# Zig Desk

开始开发前请先阅读 [`AGENTS.md`](AGENTS.md)；其中说明 Windows shell 选择、本地 zig-kit 同步和打包命令。


## 笔记

点顶部「＋」，再选择「笔记」进入笔记库。左侧可以新建文件或文件夹、按文件名升降序排列、筛选收藏，以及按文件名搜索。文件夹建在笔记库中；已打开或保存的 Markdown 文件会加入列表，原文件不会被移动。每条笔记右侧的星标可设置或取消收藏，已保存笔记的收藏会保留到下次启动。

笔记一次打开一份文档，默认进入所见即所得。用底部 `</>` 切换源码；切换、关闭有未保存的更改时会先确认。检测到原文件在外部被修改时可另存为。

右键点击笔记可从正文生成名称、修改笔记库显示名、用系统默认应用打开已保存的文件、收藏、导出 Markdown 副本或删除。删除已保存的笔记只移除笔记库条目，不会删除原文件。

## Windows 打包

安装 Zig 0.17.1。运行打包脚本前，它会确保同级 `../zig-kit` checkout 存在并更新干净的 `main` 工作树；首次运行前需要能访问 GitHub。


```bat
scripts\build-app.bat

```

脚本运行 ReleaseSafe 测试和离屏冒烟，将 `zig-desk.exe`、`zig-desk-platform-probe.exe` 和许可证安装到 `dist\`。

| 清理模式 | 打包成功后的操作 |
| --- | --- |
| `light`（默认） | 回收本项目 `.zig-cache\` |
| `none` | 保留缓存和中间产物 |
| `full` | 额外清理已知的中间 EXE 和 PDB |

zig-kit 的 `.zig-cache\curl` 原生依赖缓存不会被 zig-desk 的清理脚本删除。清理可单独运行 `scripts\clean.bat [none|light|full]`，默认 `full`。CI 可设置 `CI=true` 关闭暂停，或通过 `ZIG_EXE` 指定 Zig 的绝对路径。
