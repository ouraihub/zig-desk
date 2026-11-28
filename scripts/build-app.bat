@echo off
setlocal EnableExtensions DisableDelayedExpansion
pushd "%~dp0.." || goto fail

where zig.exe >nul 2>&1 || goto no_zig
set "curl_cache=..\zig-kit\.zig-cache\curl"
if not exist "%curl_cache%\build-cares-1.34.9\lib\libcurl.a" goto no_transport
if not exist "%curl_cache%\c-ares-1.34.9-install\lib\libcares.a" goto no_transport
set "stage=zig-out\acceptance-release"
echo [1/2] Checking, testing, and building Windows x64 ReleaseSafe...
zig fmt --check build.zig src tests || goto fail_root
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe --prefix "%stage%" test install || goto fail_root

echo [2/2] Copying executables to dist...
if not exist "dist\" (
    mkdir "dist" || goto fail_root
)
if not exist "dist\licenses\" (
    mkdir "dist\licenses" || goto fail_root
)
copy /b /y "src\icons\LICENSE-LUCIDE" "dist\licenses\LICENSE-LUCIDE" >nul || goto fail_root
copy /b /y "..\zig-kit\src\ai_ui\picker_assets\LICENSE-REMIX" "dist\licenses\LICENSE-REMIX" >nul || goto fail_root
copy /b /y "src\models\provider_logos\LICENSE" "dist\licenses\LICENSE-Provider-Logos" >nul || goto fail_root
copy /b /y "..\zig-kit\src\ai\LICENSE-OMP-model-reference" "dist\licenses\LICENSE-OMP-model-reference" >nul || goto fail_root
copy /b /y "%curl_cache%\curl-8.23.0\COPYING" "dist\licenses\LICENSE-curl" >nul || goto fail_root
copy /b /y "%curl_cache%\c-ares-1.34.9\LICENSE.md" "dist\licenses\LICENSE-c-ares" >nul || goto fail_root
copy /b /y "%stage%\bin\zig-desk.exe" "dist\zig-desk.exe" >nul || goto fail_root
copy /b /y "%stage%\bin\zig-desk-platform-probe.exe" "dist\zig-desk-platform-probe.exe" >nul || goto fail_root
echo Workbench: "%CD%\dist\zig-desk.exe"
echo Platform probe: "%CD%\dist\zig-desk-platform-probe.exe"
popd
if /i not "%CI%"=="true" pause
exit /b 0

:no_zig
echo ERROR: Install Zig 0.17.1 and add zig.exe to PATH. 1>&2
goto fail_root
:no_transport
echo ERROR: First run powershell -NoProfile -File ..\zig-kit\scripts\build-curl.ps1. 1>&2
:fail_root
popd
:fail
echo ERROR: Packaging failed. Review the output above and close any running dist executables. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
