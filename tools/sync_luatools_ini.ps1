# sync_luatools_ini.ps1 —— 把 LuaTools 工程的文件清单同步成烧录快照的现状
#
# 为什么要这个 (2026-12-03 踩到了):
#   LuaTools 把每个工程的【文件清单】存在 <LuaTools>\project\*.ini 里,
#   按目录分节:
#       [D:\...\build\lua_burn_prod\iot]
#       iot.lua =
#       vkboxlite.lua =
#   它【不扫描目录】, 合并时按 ini 里的清单去找文件。所以:
#     · 快照里删了文件 (iot/pullcfg.lua / iot/topo.lua) 而 ini 还留着 ->
#       "合并失败: 文件 xxx 不存在"
#     · 快照里新加了文件 (iot/vkboxlite*.lua) 而 ini 里没有 ->
#       新模块【根本没烧进去】, 烧出来是旧版 —— 这个更可怕, 因为不报错
#   所以每次重新生成快照后, 必须把这个清单同步一次。
#
# 用法:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync_luatools_ini.ps1
#   powershell ... -Snapshot "D:\...\build\lua_burn_prod"     # 指定快照
#   powershell ... -ProjectDir "D:\LuaTools\project"           # 指定工程目录
#
# ⚠️ 改 ini 之前先关掉 LuaTools: 它退出时会拿内存里的工程列表把 ini 写回去,
#   会把我们的修改盖掉。改完再打开。

param(
    # 烧录快照目录(默认取 build\lua_burn_prod)
    [string]$Snapshot = '',
    # LuaTools 工程目录(默认自动找)
    [string[]]$ProjectDir = @(),
    # 只看不说, 不改文件
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $Snapshot) {
    $Snapshot = Join-Path $repoRoot 'build\lua_burn_prod'
}
if (-not (Test-Path $Snapshot)) {
    Write-Host ("快照目录不存在: {0} (先跑 tools\prep_burn.ps1)" -f $Snapshot) -ForegroundColor Red
    exit 2
}
$snapRoot = (Resolve-Path $Snapshot).Path.TrimEnd('\')

# ---- 找 LuaTools 的工程目录 ----
if ($ProjectDir.Count -eq 0) {
    $cands = @(
        (Join-Path $env:USERPROFILE 'LuaTools\project'),
        'D:\LuaTools\project',
        'C:\LuaTools\project',
        'C:\Program Files\LuaTools\project',
        (Join-Path $env:LOCALAPPDATA 'LuaTools\project')
    )
    foreach ($d in @('C:\', 'D:\', 'E:\')) {
        if (Test-Path $d) {
            Get-ChildItem $d -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^LuaTools?$' } |
                ForEach-Object { $cands += (Join-Path $_.FullName 'project') }
        }
    }
    $ProjectDir = @($cands | Where-Object { Test-Path $_ } | Select-Object -Unique)
}
if ($ProjectDir.Count -eq 0) {
    Write-Host "找不到 LuaTools 工程目录, 请用 -ProjectDir 指定" -ForegroundColor Yellow
    exit 2
}

# ---- 快照现状: 目录 -> 文件名列表 ----
$map = [ordered]@{}
Get-ChildItem $snapRoot -Recurse -Filter *.lua | ForEach-Object {
    $dir = $_.Directory.FullName.TrimEnd('\')
    if (-not $map.Contains($dir)) { $map[$dir] = New-Object System.Collections.ArrayList }
    [void]$map[$dir].Add($_.Name)
}
# 排序: 子目录在前(按名), 根目录最后 —— 跟 LuaTools 自己写的顺序一致
$dirs = @($map.Keys | Sort-Object)
$rootDir = $snapRoot
$ordered = @($dirs | Where-Object { $_ -ne $rootDir }) + @($rootDir)

$total = 0
foreach ($d in $ordered) { $total += $map[$d].Count }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$changed = 0
$scanned = 0
$seenIni = @{}

foreach ($pd in $ProjectDir) {
    Get-ChildItem $pd -Filter *.ini -File | ForEach-Object {
        $ini = $_.FullName
        if ($seenIni.ContainsKey($ini)) { return }   # 同一个 ini 只处理一次
        $seenIni[$ini] = $true
        $bytes = [System.IO.File]::ReadAllBytes($ini)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
        if ($hasBom) { $text = $text.Substring(1) }
        $scanned++
        # 只处理【引用了这个快照目录】的工程
        if ($text -notlike ('*' + $snapRoot + '*')) { return }

        $lines = $text -split "`r`n"
        # 找到第一个属于快照的节, 之前的原样保留([info] 等)
        $cut = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $m = [regex]::Match($lines[$i], '^\[(.+)\]$')
            if ($m.Success -and $m.Groups[1].Value.TrimEnd('\').StartsWith($snapRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                $cut = $i
                break
            }
        }
        if ($cut -lt 0) {
            Write-Host ("  {0}: 没找到快照对应的节, 跳过" -f $_.Name) -ForegroundColor Yellow
            return
        }
        $head = @()
        if ($cut -gt 0) { $head = $lines[0..($cut - 1)] }

        # 按现状重建文件清单节
        $out = New-Object System.Collections.ArrayList
        foreach ($l in $head) { [void]$out.Add($l) }
        foreach ($d in $ordered) {
            [void]$out.Add(('[' + $d + ']'))
            foreach ($f in ($map[$d] | Sort-Object)) { [void]$out.Add(($f + ' = ')) }
            [void]$out.Add('')
        }
        $newText = ($out -join "`r`n")
        if ($newText -eq $text) {
            Write-Host ("  {0}: 清单已经是最新的" -f $_.Name) -ForegroundColor DarkGray
            return
        }
        $changed++
        if ($Check) {
            Write-Host ("  {0}: 需要同步(现在改? 去掉 -Check 就会写)" -f $_.Name) -ForegroundColor Yellow
            return
        }
        [System.IO.File]::WriteAllText($ini, $newText, $(if ($hasBom) { (New-Object System.Text.UTF8Encoding($true)) } else { $utf8NoBom }))
        Write-Host ("  {0}: 已同步 -> {1} 个文件 / {2} 个目录" -f $_.Name, $total, $ordered.Count) -ForegroundColor Green
    }
}

Write-Host ""
Write-Host ("快照: {0}" -f $snapRoot)
Write-Host ("文件: {0} 个, 目录: {1} 个" -f $total, $ordered.Count)
if ($changed -eq 0 -and -not $Check) {
    Write-Host "没有需要改的工程(或者清单已经一致)" -ForegroundColor DarkGray
} elseif ($Check) {
    Write-Host "(--Check: 只看没改)" -ForegroundColor DarkGray
}
Write-Host "提醒: 改 ini 之前请先关掉 LuaTools, 改完再打开 —— 它退出时会用内存里的列表盖回去" -ForegroundColor Yellow
