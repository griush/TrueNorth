@echo off
rem Like build.sh, for Windows. See there for what each option is for.
rem Usage: build.bat [release] [run]
rem        build.bat test
rem        build.bat terrain            (the generator: build\terrain.exe)
rem        build.bat packs              (makes the trees in assets\packs again, from assets\models)
rem        build.bat bundle [--tools]   (build\fsim\: a folder that works anywhere, there is nothing to install)
setlocal
cd /d "%~dp0"
if not exist build\shaders mkdir build\shaders
rem From the submodule in assets\. The game works without them, but there isn't much to see then.
set assets=earth\world.terrain earth\world_colors.bin earth\airports.txt earth\plants.txt earth\timezones.txt sky\stars.bin sky\moon.jpg packs\ground.pack packs\trees.pack

if "%~1"=="test" (
	for %%p in (flight earth astronomy terrain airports weather vegetation folders source pack) do (
		odin test %%p -collection:forge=forge -out:build/%%~np_test.exe -vet -strict-style || exit /b 1
	)
	call forge\build.bat test
	exit /b
)

if "%~1"=="packs" (
	odin build tools/packs -out:build/packs.exe -vet -strict-style -o:speed || exit /b 1
	build\packs.exe
	exit /b
)

if "%~1"=="terrain" (
	if not exist data\terrain mkdir data\terrain
	call :make_data data || exit /b 1
	call :build_tools build/terrain.exe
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
if defined run build\fsim-dev.exe
exit /b

:bundle
if not "%~2"=="" if not "%~2"=="--tools" (
	echo unknown argument: %~2
	exit /b 1
)
rem Only replaces our own files: somebody may have played in it, and have terrain and settings there.
if exist build\fsim\fsim.exe del build\fsim\fsim.exe
if exist build\fsim\terrain.exe del build\fsim\terrain.exe
if exist build\fsim\data\devices rmdir /s /q build\fsim\data\devices
for %%f in (%assets%) do if exist build\fsim\data\%%f del build\fsim\data\%%f
call :make_data build\fsim\data || exit /b 1
rem Others should get all of it.
if defined missing exit /b 1
copy /y README.md build\fsim >nul || exit /b 1
rem Without this subsystem, a black window would open behind the game.
set flags=-o:speed -define:BUNDLE=true -subsystem:windows
call :build_game build/fsim/fsim.exe || exit /b 1
if "%~2"=="--tools" call :build_tools build/fsim/terrain.exe || exit /b 1
echo The bundle is in build\fsim
if exist build\fsim\data\terrain echo It also has data\terrain from before. Remove that if you want to share it.
if exist build\fsim\data\settings echo It also has data\settings from before. Remove that if you want to share it.
if exist build\fsim\data\cache echo It also has data\cache from before. Remove that if you want to share it.
exit /b 0

rem What the game reads when it starts, in this folder. Terrain is generated, see the README.
:make_data
for %%d in (devices earth sky packs) do if not exist %1\%%d mkdir %1\%%d
copy /y devices\*.ini %1\devices >nul || exit /b 1
set missing=
for %%f in (%assets%) do call :copy_asset %1 %%f || exit /b 1
if defined missing (
	echo Not in assets\:%missing%
	echo To get them, install git-lfs, and then: git lfs install, git submodule update --init, git -C assets lfs pull
)
exit /b 0

rem Without Git LFS, git leaves a small text instead of our large files.
:copy_asset
if not exist assets\%2 goto no_asset
findstr /b /c:"version https://git-lfs" assets\%2 >nul && goto no_asset
copy /y assets\%2 %1\%2 >nul || exit /b 1
exit /b 0
:no_asset
set missing=%missing% %2
exit /b 0

rem Makes the file %1, with %flags%. Those are not an argument, because cmd would split -define:BUNDLE=true at the =.
:build_game
for %%s in (shaders\*.slang) do (
	call :compile_shader %%s build\shaders\%%~ns.spv
	if errorlevel 1 exit /b 1
)
call forge\build.bat
if errorlevel 1 exit /b 1
odin build . -collection:forge=forge -out:%1 -vet -strict-style %flags% || exit /b 1
exit /b 0

:build_tools
odin build tools/terrain -out:%1 -vet -strict-style -o:speed || exit /b 1
exit /b 0

:compile_shader
slangc %1 -o %2 -I forge/gpu -I shaders/common -target spirv -profile spirv_1_6 ^
	-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major ^
	-warnings-as-errors all -warnings-disable 41012 || exit /b 1
exit /b 0
