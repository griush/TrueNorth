@echo off
rem Windows counterpart of build.sh, see there for the options.
rem Usage: build.bat [release] [run]
rem        build.bat test
rem        build.bat bundle             (portable distribution in build\fsim\)
setlocal
cd /d "%~dp0"
if not exist build\shaders mkdir build\shaders
rem Provided by the submodule in assets\. Optional at runtime.
set assets=devices\logitech_x52_pro.ini devices\sony_gamepad.ini earth\world.terrain earth\world_colors.bin earth\world_lights.bin earth\airports.txt earth\plants.txt earth\timezones.txt sky\stars.bin sky\moon.jpg packs\default.pack

if "%~1"=="test" (
	for %%p in (flight earth astronomy terrain airports roads buildings weather vegetation folders source pack asset_manager) do (
		odin test %%p -collection:forge=forge -out:build/%%~np_test.exe -vet -strict-style || exit /b 1
	)
	call forge\build.bat test
	exit /b
)

if "%~1"=="bundle" goto bundle

set flags=-debug
set run=
:next
if "%~1"=="" goto build
if "%~1"=="release" (
	set flags=-o:speed
) else if "%~1"=="run" (
	set run=1
) else (
	echo unknown argument: %~1
	exit /b 1
)
shift
goto next

:build
if not exist data\terrain mkdir data\terrain
call :make_data data || exit /b 1
call :build_game build/fsim-dev.exe || exit /b 1
if not defined run exit /b
rem Use the data directory of the repository. setlocal limits this to the child process.
set "FSIM_DATA=%cd%"
build\fsim-dev.exe
exit /b

:bundle
if not "%~2"=="" (
	echo unknown argument: %~2
	exit /b 1
)
rem Only replaces distributed files, and preserves user data such as terrain and settings.
if exist build\fsim\fsim.exe del build\fsim\fsim.exe
if exist build\fsim\terrain.exe del build\fsim\terrain.exe
for %%f in (%assets% index.txt) do if exist build\fsim\data\%%f del build\fsim\data\%%f
call :make_data build\fsim\data || exit /b 1
rem A distribution must be complete.
if defined missing exit /b 1
copy /y README.md build\fsim >nul || exit /b 1
rem The windows subsystem prevents a console window.
set flags=-o:speed -define:BUNDLE=true -subsystem:windows
call :build_game build/fsim/fsim.exe || exit /b 1
echo Bundle created in build\fsim
if exist build\fsim\data\terrain echo The bundle contains user data in data\terrain. Remove it before distribution.
if exist build\fsim\data\settings echo The bundle contains user data in data\settings. Remove it before distribution.
if exist build\fsim\data\cache echo The bundle contains user data in data\cache. Remove it before distribution.
exit /b 0

rem Creates the data directory. Regional terrain is generated separately, see the README.
:make_data
for %%d in (devices earth sky packs) do if not exist %1\%%d mkdir %1\%%d
rem Embedded in the executable since.
if exist %1\devices\keyboard.ini del %1\devices\keyboard.ini
set missing=
for %%f in (%assets%) do call :copy_asset %1 %%f || exit /b 1
if defined missing (
	echo Missing in assets\:%missing%
	echo Install git-lfs, then run: git lfs install, git submodule update --init, git -C assets lfs pull
	echo Alternatively, install them at runtime with the Asset Manager, F8.
	exit /b 0
)
rem Installed versions, for `fsim assets`.
copy /y assets\index.txt %1\index.txt >nul || exit /b 1
exit /b 0

rem Without Git LFS, large files are pointer files.
:copy_asset
if not exist assets\%2 goto no_asset
findstr /b /c:"version https://git-lfs" assets\%2 >nul && goto no_asset
copy /y assets\%2 %1\%2 >nul || exit /b 1
exit /b 0
:no_asset
set missing=%missing% %2
exit /b 0

rem Builds the executable %1 with %flags%. The flags are not passed as an argument, as cmd splits -define:BUNDLE=true at the =.
:build_game
for %%s in (shaders\*.slang) do (
	call :compile_shader %%s build\shaders\%%~ns.spv
	if errorlevel 1 exit /b 1
)
call forge\build.bat
if errorlevel 1 exit /b 1
rem MAX_DIMENSIONS is raised for the generator, as the night lights image exceeds the default limit.
odin build . -collection:forge=forge -out:%1 -vet -strict-style -define:MAX_DIMENSIONS=100000000 %flags% || exit /b 1
exit /b 0

:compile_shader
slangc %1 -o %2 -I forge/gpu -I shaders/common -target spirv -profile spirv_1_6 ^
	-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major ^
	-warnings-as-errors all -warnings-disable 41012 || exit /b 1
exit /b 0
