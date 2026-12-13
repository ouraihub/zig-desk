# Zig Desk

## Windows 打包

安装 Zig 0.17.1，保持 `zig-kit` 与本项目位于同一父目录。首次构建前，从本项目根目录准备传输依赖。

```bat
powershell -NoProfile -File ..\zig-kit\scripts\build-curl.ps1
scripts\build-app.bat
```

脚本运行 ReleaseSafe 测试和离屏冒烟，将 `zig-desk.exe`、`zig-desk-platform-probe.exe` 和许可证安装到 `dist\`。

| 清理模式 | 打包成功后的操作 |
| --- | --- |
| `light`（默认） | 回收本项目 `.zig-cache\` |
| `none` | 保留缓存和中间产物 |
| `full` | 额外清理已知的中间 EXE 和 PDB |

`dist\` 中的用户数据、验收截图和 zig-kit 的传输依赖均保留。清理可单独运行 `scripts\clean.bat [none|light|full]`，默认 `full`。CI 可设置 `CI=true` 关闭暂停，或通过 `ZIG_EXE` 指定 Zig 的绝对路径。
