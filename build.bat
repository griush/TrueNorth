@echo off
rem Windows counterpart of build.sh, see there for the options.
rem Usage: build.bat [release] [run]
rem        build.bat test
rem        build.bat bundle             (portable distribution in build\truenorth\)
setlocal
cd /d "%~dp0"
if not exist build\shaders mkdir build\shaders

if "%~1"=="test" (
	call :copy_lua build || exit /b 1
	for %%p in (aircraft electrical gltf flight earth astronomy terrain airports roads buildings weather vegetation folders source pack asset_manager) do (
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
call :build_game build/truenorth-dev.exe || exit /b 1
call :copy_lua build || exit /b 1
if not defined run exit /b
rem Use the data directory of the repository. setlocal limits this to the child process.
set "TRUENORTH_DATA=%cd%"
build\truenorth-dev.exe
exit /b

:bundle
if not "%~2"=="" (
	echo unknown argument: %~2
	exit /b 1
)
rem Preserves data, which contains installed assets, terrain and settings.
if exist build\truenorth\truenorth.exe del build\truenorth\truenorth.exe
if not exist build\truenorth mkdir build\truenorth
copy /y README.md build\truenorth >nul || exit /b 1
rem The windows subsystem prevents a console window.
set flags=-o:speed -define:BUNDLE=true -subsystem:windows
call :build_game build/truenorth/truenorth.exe || exit /b 1
call :copy_lua build\truenorth || exit /b 1
echo Bundle created in build\truenorth
if exist build\truenorth\data echo build\truenorth\data contains installed assets and user data. Remove it before distribution.
exit /b 0

rem On Windows, the Lua library of Odin is only available as a DLL, which must be next to the executable.
:copy_lua
for /f "delims=" %%r in ('odin root') do copy /y "%%r\vendor\lua\5.4\windows\lua54.dll" %1 >nul || exit /b 1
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
