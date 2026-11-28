@echo off
setlocal EnableExtensions DisableDelayedExpansion
pushd "%~dp0.." || goto fail

rem Keep dist, acceptance archives, dependencies, and runtime data.
if exist ".zig-cache\" (
    echo Removing .zig-cache...
    rd /s /q ".zig-cache" || goto fail_root
)
for %%D in ("zig-out\bin" "zig-out\acceptance-release\bin") do (
    for %%F in (zig-desk.exe zig-desk.pdb zig-desk-platform-probe.exe zig-desk-platform-probe.pdb) do (
        if exist "%%~D\%%F\" goto fail_root
        if exist "%%~D\%%F" (
            echo Removing "%%~D\%%F"...
            del /q "%%~D\%%F" || goto fail_root
            if exist "%%~D\%%F" goto fail_root
        )
    )
)
echo Cleanup complete. dist and runtime data were kept.
popd
if /i not "%CI%"=="true" pause
exit /b 0

:fail_root
popd
:fail
echo ERROR: Cleanup stopped. Check the path, permissions, and any running builds or executables. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
