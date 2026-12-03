# gen_port_probe.ps1 —— 生成 .local\portprobe\main.lua（含平台凭证，不进仓库）
#
# 凭证来源: .local\pair_<sn>.json（pair_probe 配对产物，已 gitignore）
# 用法:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\gen_port_probe.ps1
#   然后把 .local\portprobe 选成 LuaTools 的脚本目录烧进去。

param(
    [string]$PairFile = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

if (-not $PairFile) {
    $cand = Get-ChildItem (Join-Path $root '.local') -Filter 'pair_*.json' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $cand) { throw "找不到 .local\pair_*.json；先用 tools\pair_probe.js 配对" }
    $PairFile = $cand.FullName
}

$j = Get-Content $PairFile -Raw | ConvertFrom-Json
if (-not $j.url -or -not $j.username -or -not $j.secret) {
    throw "pair 文件缺 url/username/secret: $PairFile"
}

$uri = [System.Uri]$j.url
$h = $uri.Host
if (-not $h) { $h = 'dz.voltkun.com' }

function Esc([string]$s) {
    if ($null -eq $s) { return '' }
    return ($s -replace '\\', '\\\\' -replace '"', '\"')
}

$tpl = Get-Content (Join-Path $PSScriptRoot 'portprobe_main.lua') -Raw
$tpl = $tpl.Replace('__HOST__', (Esc $h))
$tpl = $tpl.Replace('__CLIENTID__', (Esc $j.clientId))
$tpl = $tpl.Replace('__USERNAME__', (Esc $j.username))
$tpl = $tpl.Replace('__SECRET__', (Esc $j.secret))

$outDir = Join-Path $root '.local\portprobe'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$outFile = Join-Path $outDir 'main.lua'
[System.IO.File]::WriteAllText($outFile, $tpl, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "pair file : $PairFile"
Write-Host "host      : $h"
Write-Host "username  : $($j.username)"
Write-Host "written   : $outFile"
Write-Host ""
Write-Host "烧录: LuaTools 脚本目录选 $outDir ，选项选「无调试信息」"
Write-Host "测完重烧: build\lua_burn_prod"
