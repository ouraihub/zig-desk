@echo off
setlocal EnableExtensions EnableDelayedExpansion
set "clean_mode=%~1"
if not defined clean_mode set "clean_mode=light"
if not "%~2"=="" goto usage
set "required_version=0.17.1"
set "zig_kit_hash=zig_kit-0.0.1-oIoEIPFvGwCcFhNTbs55cOYQgKUT9Q_KmkgeILMMZOYy"
set "zig_kit_source=github:37c1dfe9a1348b93548a8e25d6d13bbe21888688"
if /i not "%clean_mode%"=="none" if /i not "%clean_mode%"=="light" if /i not "%clean_mode%"=="full" goto usage
pushd "%~dp0.." || goto fail
set "zig_kit_dir=%CD%\..\zig-kit"
set "kit_packages=%CD%\.zig-cache\desk-pkgs"
if /i "%DEV_LOCAL_KIT%"=="1" set "kit_packages=%CD%\.zig-cache\kit-pkgs-dev"
set "kit_package=%kit_packages%\%zig_kit_hash%"
set "kit_source_dir=%kit_package%"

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
findstr /L /C:"git+https://github.com/ouraihub/zig-kit.git#%zig_kit_source:~7%" build.zig.zon >nul || goto lock_mismatch
findstr /L /C:"%zig_kit_hash%" build.zig.zon >nul || goto lock_mismatch
set "ZIG_LOCAL_PKG_DIR=%kit_packages%"
if /i "%DEV_LOCAL_KIT%"=="1" (
    if not exist "%zig_kit_dir%\build.zig.zon" goto no_kit
    if exist "%kit_package%\" rmdir /s /q "%kit_package%"
    mkdir "%kit_package%" || goto no_kit
    robocopy "%zig_kit_dir%" "%kit_package%" /E /XD .git .zig-cache zig-out dist >nul
    if errorlevel 8 goto no_kit
    set "zig_kit_source=local:%zig_kit_dir%"
    set "kit_source_dir=%zig_kit_dir%"
) else (
    "%zig_path%" build --fetch=all --cache-poison=poisoned || goto no_packages
)
if not exist "%kit_package%\build.zig" goto no_kit
echo ZigUI source and package from build.zig.zon:
findstr /L /C:"github.com/ouraihub/zigui.git#" /C:"zigui-0." build.zig.zon || goto lock_mismatch
echo zig-kit source: "%zig_kit_source%"
echo zig-kit package: "%kit_package%"
set "curl_cache=%CD%\.zig-cache\curl"
set "ZIG_KIT_CURL_CACHE=%curl_cache%"
if not exist "%curl_cache%\curl-8.23.0\include\curl\curl.h" goto build_transport
if not exist "%curl_cache%\build-cares-1.34.9\lib\libcurl.a" goto build_transport
if not exist "%curl_cache%\c-ares-1.34.9-install\lib\libcares.a" goto build_transport
goto transport_ready
:build_transport
echo curl dependencies are missing; building them with BAT...
call "%kit_source_dir%\scripts\build-curl.bat" "%curl_cache%" || goto no_transport
if not exist "%curl_cache%\curl-8.23.0\include\curl\curl.h" goto no_transport
if not exist "%curl_cache%\build-cares-1.34.9\lib\libcurl.a" goto no_transport
if not exist "%curl_cache%\c-ares-1.34.9-install\lib\libcares.a" goto no_transport
:transport_ready
set "stage=zig-out\acceptance-release"
set "phase=build and test"
echo [1/3] Checking, testing, and building Windows x64 ReleaseSafe...
"%zig_path%" fmt --check build.zig src tests || goto fail_root
"%zig_path%" build --cache-poison=poisoned -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe --prefix "%stage%" test install --summary all || goto fail_root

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
call :install "src\models\provider_logos\LICENSE" "dist\licenses\LICENSE-Provider-Logos" || goto fail_root
call :install "%kit_source_dir%\src\ai\LICENSE-OMP-model-reference" "dist\licenses\LICENSE-OMP-model-reference" || goto fail_root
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
:lock_mismatch
echo ERROR: Missing ZigUI dependency or stale Kit pin. Check build.zig.zon. 1>&2
goto fail_root
:no_packages
echo ERROR: Could not fetch the locked Desk dependencies. 1>&2
goto fail_root
:no_kit
echo ERROR: Could not fetch the pinned zig-kit repository. Check GitHub access and the local sibling path. 1>&2
goto fail_root
:no_transport
echo ERROR: curl dependencies are unavailable. Run "%kit_source_dir%\scripts\build-curl.bat" "%curl_cache%" for diagnostics. 1>&2
:fail_root
popd
:fail
if not defined phase set "phase=prerequisite checks"
echo ERROR: Packaging failed during %phase%. Intermediate files were kept. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
