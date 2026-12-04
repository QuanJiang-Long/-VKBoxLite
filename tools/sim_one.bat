@echo off
rem ============================================================
rem  sim_one.bat — 只跑一个测试并把模拟器的【全部】输出打出来
rem  (run_lua_tests.bat 只在失败时回显 FAIL 行, 看不到 PASS 时的
rem   "64 个地址的常驻增量 xx KB" 那行, 没法比对数字)
rem
rem  用法: tools\sim_one.bat test_infer_mem.lua
rem ============================================================
setlocal enabledelayedexpansion
cd /d %~dp0..

set "SIMDIR=%~dp0..\.simulator\LuatOS_PC"
set "SIM32=%SIMDIR%\luatos-pc.exe"
set "SIM_STAGE=%TEMP%\vkboxlite_sim_one"
if exist "!SIM_STAGE!" rd /s /q "!SIM_STAGE!"
md "!SIM_STAGE!"
copy /y "!SIM32!" "!SIM_STAGE!" >nul
if exist "!SIMDIR%\luat_uart_i686.dll" copy /y "!SIMDIR%\luat_uart_i686.dll" "!SIM_STAGE!" >nul
copy /y "%~dp0luatos_pc_main.lua" "!SIM_STAGE!\main.lua" >nul
robocopy firmware "!SIM_STAGE!\lua" /MIR /NJH /NJS /NDL /NFL /NP >nul
if exist "!SIM_STAGE!\lua\main.lua" del /q "!SIM_STAGE!\lua\main.lua"
robocopy tests\lua "!SIM_STAGE!\tests" /MIR /NJH /NJS /NDL /NFL /NP >nul
set "LUA_TEST=%~1"
pushd "!SIM_STAGE!"
"!SIM32!" .
popd
endlocal
