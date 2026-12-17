@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "clean_mode=%~1"
if not defined clean_mode set "clean_mode=light"
if not "%~2"=="" goto usage
if /i not "%clean_mode%"=="none" if /i not "%clean_mode%"=="light" if /i not "%clean_mode%"=="full" goto usage
pushd "%~dp0.." || goto fail

set "required_version=0.17.1"
set "zig_path="
if defined ZIG_EXE (
    for %%I in ("%ZIG_EXE%") do set "zig_path=%%~fI"
) else (
    for /f "delims=" %%I in ('where.exe zig.exe 2^>nul') do if not defined zig_path set "zig_path=%%I"
)
if not defined zig_path goto no_zig
if not exist "%zig_path%" goto no_zig
set "zig_version="
for /f "delims=" %%V in ('call "%zig_path%" version ^|^| echo ZIG_VERSION_FAILED') do (
    if defined zig_version goto wrong_zig
    set "zig_version=%%V"
)
if not "%zig_version%"=="%required_version%" goto wrong_zig
set "curl_cache=..\zig-kit\.zig-cache\curl"
if not exist "%curl_cache%\build-cares-1.34.9\lib\libcurl.a" goto no_transport
if not exist "%curl_cache%\c-ares-1.34.9-install\lib\libcares.a" goto no_transport
set "stage=zig-out\acceptance-release"
set "phase=build and test"
echo [1/3] Checking, testing, and building Windows x64 ReleaseSafe...
"%zig_path%" fmt --check build.zig src tests || goto fail_root
"%zig_path%" build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe --prefix "%stage%" test install --summary all || goto fail_root

set "phase=offscreen smoke"
echo [2/3] Running offscreen smoke tests...
rem Snapshot mode without a data override does not open the Desk user store.
set "ZIG_DESK_DATA_DIR="
call :smoke zig-desk || goto fail_root
call :smoke zig-desk-platform-probe || goto fail_root

set "phase=installation and verification"
echo [3/3] Installing and verifying release files in dist...
if not exist "dist\" (
    mkdir "dist" || goto fail_root
)
if not exist "dist\licenses\" (
    mkdir "dist\licenses" || goto fail_root
)
call :install "src\icons\LICENSE-LUCIDE" "dist\licenses\LICENSE-LUCIDE" || goto fail_root
call :install "..\zig-kit\src\ai_ui\picker_assets\LICENSE-REMIX" "dist\licenses\LICENSE-REMIX" || goto fail_root
call :install "src\models\provider_logos\LICENSE" "dist\licenses\LICENSE-Provider-Logos" || goto fail_root
call :install "..\zig-kit\src\ai\LICENSE-OMP-model-reference" "dist\licenses\LICENSE-OMP-model-reference" || goto fail_root
call :install "%curl_cache%\curl-8.23.0\COPYING" "dist\licenses\LICENSE-curl" || goto fail_root
call :install "%curl_cache%\c-ares-1.34.9\LICENSE.md" "dist\licenses\LICENSE-c-ares" || goto fail_root
call :install "%stage%\bin\zig-desk.exe" "dist\zig-desk.exe" || goto fail_root
call :install "%stage%\bin\zig-desk-platform-probe.exe" "dist\zig-desk-platform-probe.exe" || goto fail_root
echo Workbench: "%CD%\dist\zig-desk.exe"
echo Platform probe: "%CD%\dist\zig-desk-platform-probe.exe"
if /i not "%clean_mode%"=="none" (
    call :post_clean || goto cleanup_failed
)
popd
if /i not "%CI%"=="true" pause
exit /b 0

:smoke
set "snapshot=%CD%\%stage%\%~1-smoke.png"
if not exist "%stage%\bin\%~1.exe" exit /b 1
if exist "%snapshot%\" exit /b 1
if exist "%snapshot%" del /q "%snapshot%" || exit /b 1
if exist "%snapshot%" exit /b 1
start "" /wait "%stage%\bin\%~1.exe" "--nanoui-snapshot=%snapshot%" || exit /b 1
if not exist "%snapshot%" exit /b 1
for %%I in ("%snapshot%") do if "%%~zI"=="0" exit /b 1
exit /b 0

:install
if not exist "%~1" goto install_failed
if exist "%~1\" goto install_failed
if exist "%~2\" goto install_failed
copy /b /y "%~1" "%~2" >nul || goto install_failed
fc.exe /b "%~1" "%~2" >nul || goto install_failed
exit /b 0

:install_failed
echo ERROR: Could not install or verify "%~2" from "%~1". 1>&2
exit /b 1

:post_clean
setlocal
set "CI=true"
echo [post-clean] %clean_mode%
call "%~dp0clean.bat" %clean_mode%
endlocal & exit /b %errorlevel%

:cleanup_failed
popd
echo ERROR: Release installed to dist, but post-package cleanup failed. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1

:usage
echo Usage: %~nx0 [none^|light^|full] 1>&2
exit /b 2

:no_zig
echo ERROR: Install Zig %required_version% on PATH or set ZIG_EXE to its absolute path. 1>&2
goto fail_root
:wrong_zig
echo ERROR: Expected Zig %required_version% from "%zig_path%". 1>&2
goto fail_root
:no_transport
echo ERROR: First run powershell -NoProfile -File ..\zig-kit\scripts\build-curl.ps1. 1>&2
:fail_root
popd
:fail
if not defined phase set "phase=prerequisite checks"
echo ERROR: Packaging failed during %phase%. Intermediate files were kept. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
set "zig_kit_dir=%CD%\..\zig-kit"
where.exe git.exe >nul 2>nul || goto no_git
if not exist "%zig_kit_dir%\build.zig" (
    set "zig_kit_parent=%CD%\.."
    if not exist "%zig_kit_parent%\" mkdir "%zig_kit_parent%\" || goto no_kit
    echo Cloning zig-kit from GitHub main...
    git.exe clone --filter=blob:none --branch main --single-branch https://github.com/ouraihub/zig-kit.git "%zig_kit_dir%" || goto no_kit
) else (
    pushd "%zig_kit_dir%" || goto no_kit
    for /f "delims=" %%S in ('git.exe status --porcelain') do (popd & goto zig_kit_local)
    echo Updating zig-kit from GitHub main...
    git.exe pull --ff-only origin main || (popd & goto no_kit)
    popd
)
goto zig_kit_ready
:zig_kit_local
echo zig-kit has local changes; using the existing checkout without pulling.
:zig_kit_ready
if not exist "%zig_kit_dir%\build.zig" goto no_kit

set "required_version=0.17.1"
set "zig_path="
if defined ZIG_EXE (
    for %%I in ("%ZIG_EXE%") do set "zig_path=%%~fI"
) else (
    for /f "delims=" %%I in ('where.exe zig.exe 2^>nul') do if not defined zig_path set "zig_path=%%I"
)
if not defined zig_path goto no_zig
if not exist "%zig_path%" goto no_zig
set "zig_version="
for /f "delims=" %%V in ('call "%zig_path%" version ^|^| echo ZIG_VERSION_FAILED') do (
    if defined zig_version goto wrong_zig
    set "zig_version=%%V"
)
if not "%zig_version%"=="%required_version%" goto wrong_zig
set "curl_cache=%zig_kit_dir%\.zig-cache\curl"
pushd "%zig_kit_dir%" || goto no_kit
for %%I in (".zig-cache\curl") do set "curl_cache_absolute=%%~fI"
popd
set "ZIG_KIT_CURL_CACHE=%curl_cache_absolute%"
if not exist "%curl_cache%\curl-8.23.0\include\curl\curl.h" goto build_transport
if not exist "%curl_cache%\build-cares-1.34.9\lib\libcurl.a" goto build_transport
if not exist "%curl_cache%\c-ares-1.34.9-install\lib\libcares.a" goto build_transport
goto transport_ready
:build_transport
echo curl dependencies are missing; building them with BAT...
call %zig_kit_dir%\scripts\build-curl.bat "%curl_cache%" || goto no_transport
if not exist "%curl_cache%\curl-8.23.0\include\curl\curl.h" goto no_transport
if not exist "%curl_cache%\build-cares-1.34.9\lib\libcurl.a" goto no_transport
if not exist "%curl_cache%\c-ares-1.34.9-install\lib\libcares.a" goto no_transport
:transport_ready
set "stage=zig-out\acceptance-release"
set "phase=build and test"
echo [1/3] Checking, testing, and building Windows x64 ReleaseSafe...
"%zig_path%" fmt --check build.zig src tests || goto fail_root
"%zig_path%" build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe --prefix "%stage%" test install --summary all || goto fail_root

set "phase=offscreen smoke"
echo [2/3] Running offscreen smoke tests...
rem Snapshot mode without a data override does not open the Desk user store.
set "ZIG_DESK_DATA_DIR="
call :smoke zig-desk || goto fail_root
call :smoke zig-desk-platform-probe || goto fail_root

set "phase=installation and verification"
echo [3/3] Installing and verifying release files in dist...
if not exist "dist\" (
    mkdir "dist" || goto fail_root
)
if not exist "dist\licenses\" (
    mkdir "dist\licenses" || goto fail_root
)
call :install "src\icons\LICENSE-LUCIDE" "dist\licenses\LICENSE-LUCIDE" || goto fail_root
call :install "..\zig-kit\src\ai_ui\picker_assets\LICENSE-REMIX" "dist\licenses\LICENSE-REMIX" || goto fail_root
call :install "src\models\provider_logos\LICENSE" "dist\licenses\LICENSE-Provider-Logos" || goto fail_root
call :install "..\zig-kit\src\ai\LICENSE-OMP-model-reference" "dist\licenses\LICENSE-OMP-model-reference" || goto fail_root
call :install "%curl_cache%\curl-8.23.0\COPYING" "dist\licenses\LICENSE-curl" || goto fail_root
call :install "%curl_cache%\c-ares-1.34.9\LICENSE.md" "dist\licenses\LICENSE-c-ares" || goto fail_root
call :install "%stage%\bin\zig-desk.exe" "dist\zig-desk.exe" || goto fail_root
call :install "%stage%\bin\zig-desk-platform-probe.exe" "dist\zig-desk-platform-probe.exe" || goto fail_root
echo Workbench: "%CD%\dist\zig-desk.exe"
echo Platform probe: "%CD%\dist\zig-desk-platform-probe.exe"
if /i not "%clean_mode%"=="none" (
    call :post_clean || goto cleanup_failed
)
popd
if /i not "%CI%"=="true" pause
exit /b 0

:smoke
set "snapshot=%CD%\%stage%\%~1-smoke.png"
if not exist "%stage%\bin\%~1.exe" exit /b 1
if exist "%snapshot%\" exit /b 1
if exist "%snapshot%" del /q "%snapshot%" || exit /b 1
if exist "%snapshot%" exit /b 1
start "" /wait "%stage%\bin\%~1.exe" "--nanoui-snapshot=%snapshot%" || exit /b 1
if not exist "%snapshot%" exit /b 1
for %%I in ("%snapshot%") do if "%%~zI"=="0" exit /b 1
exit /b 0

:install
if not exist "%~1" goto install_failed
if exist "%~1\" goto install_failed
if exist "%~2\" goto install_failed
copy /b /y "%~1" "%~2" >nul || goto install_failed
fc.exe /b "%~1" "%~2" >nul || goto install_failed
exit /b 0

:install_failed
echo ERROR: Could not install or verify "%~2" from "%~1". 1>&2
exit /b 1

:post_clean
setlocal
set "CI=true"
echo [post-clean] %clean_mode%
call "%~dp0clean.bat" %clean_mode%
endlocal & exit /b %errorlevel%

:cleanup_failed
popd
echo ERROR: Release installed to dist, but post-package cleanup failed. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1

:usage
echo Usage: %~nx0 [none^|light^|full] 1>&2
exit /b 2

:no_zig
echo ERROR: Install Zig %required_version% on PATH or set ZIG_EXE to its absolute path. 1>&2
goto fail_root
:wrong_zig
echo ERROR: Expected Zig %required_version% from "%zig_path%". 1>&2
goto fail_root
:no_git
echo ERROR: git.exe is required to fetch the pinned zig-kit checkout. 1>&2
goto fail_root
:no_kit
echo ERROR: Could not fetch the pinned zig-kit repository. Check GitHub access and the local sibling path. 1>&2
goto fail_root
:no_transport
echo ERROR: curl dependencies are unavailable. Run "%zig_kit_dir%\scripts\build-curl.bat" directly for diagnostics. 1>&2