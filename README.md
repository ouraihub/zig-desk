# Zig Desk

开始开发前请先阅读 [`AGENTS.md`](AGENTS.md)；其中说明 Windows shell 选择、本地 zig-kit 同步和打包命令。


## 笔记

点顶部「＋」，再在启动台选择「笔记」，即可直接编辑空白笔记。如果笔记标签已打开，选择「笔记」会回到原稿。用「打开笔记」打开本地 Markdown 时默认显示预览；用「编辑源码」修改，用「预览 Markdown」返回阅读。预览支持标题、项目符号、粗斜体、行内代码和代码围栏，不执行 HTML。源码编辑支持撤销和重做；检测到原文件已被修改时请另存为。当前笔记页一次只打开一份文档。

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
