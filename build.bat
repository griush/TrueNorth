@echo off
rem Like build.sh, for Windows. See there for what each option is for.
rem Usage: build.bat [release] [run]
rem        build.bat test
rem        build.bat terrain     (the generator: build\terrain.exe)
setlocal
cd /d "%~dp0"
if not exist build\shaders mkdir build\shaders

if "%~1"=="test" (
	for %%p in (flight earth astronomy terrain airports weather folders) do (
		odin test %%p -collection:forge=forge -out:build/%%~np_test.exe -vet -strict-style || exit /b 1
	)
	call forge\build.bat test
	exit /b
)

if "%~1"=="terrain" (
	if not exist data\terrain mkdir data\terrain
	odin build tools/terrain -out:build/terrain.exe -vet -strict-style -o:speed
	exit /b
)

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
rem What the game reads when it starts. Terrain is generated, see the README.
if not exist data\devices mkdir data\devices
if not exist data\terrain mkdir data\terrain
copy /y assets\devices\*.ini data\devices >nul || exit /b 1
for %%s in (shaders\*.slang) do (
	call :compile_shader %%s build\shaders\%%~ns.spv
	if errorlevel 1 exit /b 1
)
call forge\build.bat
if errorlevel 1 exit /b 1

odin build . -collection:forge=forge -out:build/fsim.exe -vet -strict-style %flags% || exit /b 1
if defined run build\fsim.exe
exit /b

:compile_shader
slangc %1 -o %2 -I forge/gpu -I shaders/common -target spirv -profile spirv_1_6 ^
	-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major ^
	-warnings-as-errors all -warnings-disable 41012 || exit /b 1
exit /b 0
