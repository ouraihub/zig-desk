# Zig Desk

开始开发前请先阅读 [`AGENTS.md`](AGENTS.md)；其中说明 Windows shell 选择、本地 zig-kit 同步和打包命令。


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
