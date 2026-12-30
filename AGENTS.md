# Zig Desk Agent Rules

作用域：本仓库。跨仓库规则同时遵守 `../AGENTS.md` 和 `../docs/05-Zig工程规范.md`。

## Shell 与工具选择

本开发环境是 Windows，但 `functions.bash` 提供的是 **Bash shell**，不是 PowerShell，也不是 `cmd.exe`。先看工具契约，再决定命令；不要把某个 Windows 提示符等同于当前执行 shell。

- 用 `functions.bash` 做只读 Git、grep 和 Zig 构建时，写 Bash 语法。先将工作目录切到 `zig-dev` 仓库根，再用相对路径进入项目；不要把开发机绝对路径写入文档或复用到其他机器：
  ```bash
  git -C zig-desk status --short --branch
  cd zig-desk && zig build test
  ```
- `.bat` / `.cmd` 的行为必须通过 `cmd.exe /d /c` 调用，或直接启动该脚本；不要在 Bash 中执行 `set VAR=value`、`call`、`copy`、`if exist`、`for %%I` 等 CMD 语法。要设置 CMD 环境变量时放进 `cmd.exe /c "set ... && script.bat"`。
- PowerShell cmdlet（`Get-ChildItem`、`Test-Path`、`Select-Object` 等）只通过 `powershell.exe -NoProfile -Command ...` 执行；不能直接输入 Bash。优先用 `functions.read` 检查文件，或用 `functions.bash` 的 `rg`、`test`、`find`、`sed`、`awk`。
- 需要编辑源码时优先用 `functions.edit` / `functions.write`；不要用 shell/Python 重写文件。需要同时做文件操作和构建时，编辑与构建分开执行，编辑完再验证。
- 每条 shell 命令都写清执行目录。含空格或非 ASCII 字符的 Windows 路径必须引用；Bash 中用单引号并用 `/`，CMD 中用双引号并用 `\`。避免在 Bash 和 CMD 之间复制未引用的反斜杠路径。
- 不要猜测状态码：脚本运行后检查实际退出码和产物；后台命令需等待其完成并读取最终输出。失败后先根据报错修正 shell/工作目录/参数，再重试。

## 构建与依赖

- Zig 版本固定为 0.17.1。构建和测试入口见 `scripts/build-app.bat`。
- 正式构建从 `build.zig.zon` 获取 ZigUI 和 Zig Kit 的精确提交及包哈希，不依赖同级仓库。只有 `DEV_LOCAL_KIT=1` 使用同级 Kit 预览，不能作为发布验收。
- Kit 的 curl/c-ares 由 `scripts/build-app.bat` 调用 Kit 脚本下载、校验和编译，缓存位于 Desk 的 `.zig-cache/curl`。单独运行 Zig 测试时设置 `ZIG_KIT_CURL_CACHE=.zig-cache/curl`，切换缓存后用 `--cache-poison=poisoned` 重新配置。
- 清理和安装脚本不得删除用户数据；新增清理范围前检查路径、junction/reparse point 和保留产物。
