# prep_burn.ps1 —— 烧录前生成"瘦身版"脚本
#
# 为什么需要: 固件脚本区只有 256KB, 而仓库里的 lua/ 源码带大量中文注释,
#   实测顶到 257KB 就烧不进去(2026-10 撞过一次, 11-12 又撞一次 —— 这次工具的
#   "257kb" 是它的取整口径, raw 只有 245.8KB, 见下面 ①)。注释对**设备**没有
#   意义(运行时直接丢掉), 却实打实占着脚本区的空间。
#
# 做法: 复制 lua/ → build/lua_burn/, 把**整行注释**清成空行(行尾注释保留,
#   避免误伤字符串里的 "--"), **行号完全不变** —— 设备 log 里的行号仍然
#   能对上仓库源码。仓库本身一个字都不改, 注释全留着。
#
# 2026-11-12 两条新增(都是被"烧不进去"逼出来的):
#   ① 脚本区余量【不能按 raw 字节算】。LuaTools 是"每个文件向上取整到 1KB, 再加
#     1 个块"来计数的 —— 本目录 21 个文件的取整浪费就有 ~10KB。上一版 stamp 报的
#     "余量 10475 字节"就是这么骗人的: raw 251669 < 262144, 工具却报
#     "文件总数据量(257kb)超过了固件脚本区空间(256kb)"。模型拿两版快照对号过:
#     0eb18da → 249.0K+1K=250K(烧得进) / 460e96c → 256.0K+1K=257K(烧不进)。
#     所以现在同时打 raw 和"工具口径", 判不判超用后者。
#   ② 顺手清掉**行首缩进**: 缩进对设备同样没有意义(运行时直接丢), 而它占 44.7KB,
#     正好是取整浪费的好几倍 —— 清完之后工具口径 257K → 215K, 真余量回到 ~41KB。
#     只动每行行首的空白, 换行一个不删, 所以**行号还是不变的**。前提已经核过:
#     全仓 0 处长字符串([[ ]]), 唯一带缩进语义的那种写法不存在, 不会改坏任何字符串。
#
# 用法:
#   1) 在仓库根跑:  powershell -ExecutionPolicy Bypass -File tools\prep_burn.ps1
#   2) LuaTools 烧录时, 脚本目录选 build\lua_burn\ (不是 lua\)
#
# 两个档 (2026-12):
#   -Profile dev  (默认) → build\lua_burn\       全量
#   -Profile prod        → build\lua_burn_prod\  只排除 lbsLoc2.lua（省 ~4K 堆 + 4K 脚本）
#   排除只作用于【烧录快照】, 仓库文件不删。
#   追加排除用 -Exclude 'bus\mon.lua' (相对 firmware\ 的路径),
#   这正是"删一个文件、读一次总数据量"的归因测量法。
#
# ⚠️ 2026-12-03 真机校准（重要，别再被"源码口径"吓住）:
#   LuaTools 数的是【编译后的脚本数据】, 不是源码字节。同一份 prod 快照实测:
#     无调试信息 → 已使用 174KB / 256KB（源码口径 244KB）
#     仅变量名   → 已使用 225KB（+51K）  且 Lua 堆空闲从 31K 掉到 12K → 设备分配失败
#     仅行号     → 268KB，合并直接失败
#   所以: 脚本区还有 ~80KB 余量, 不是瓶颈; 真正的瓶颈是 Lua 堆(307192)。
#   本脚本的"源码口径"是【保守上界】(实测系数约 0.71), 判超用下面的估算值。
#
# 安全性: 清"整行都是 -- 开头"的行(留成空行), `--[[ ... ]]` 块注释整块清空(保留
#   块后同一行的代码), 行尾注释一律不动, 每行再剥掉行首空白。换行一个不删,
#   所以行号与源文件完全一致。长字符串([[ 或 [=[ )里的缩进是数据, 检测到就
#   整个文件保留缩进不动并报警 —— 那种写法目前没有, 但也不能悄悄改坏它。

param(
    [string]$Src = (Join-Path $PSScriptRoot '..\firmware'),
    [string]$Dst = '',
    # dev = 全量；prod = 只排除 lbsLoc2.lua（省 ~4K 堆）。嗅探两个档都保留。
    # 排除只影响【烧录快照】, 仓库文件一个不删。
    [ValidateSet('dev', 'prod')]
    [string]$Profile = 'dev',
    # 追加排除(相对 firmware\ 的路径), 用来做"删一个文件量一次"的归因测量
    [string[]]$Exclude = @()
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$srcRoot = (Resolve-Path $Src).Path
if (-not $Dst) {
    $Dst = if ($Profile -eq 'prod') {
        Join-Path $PSScriptRoot '..\build\lua_burn_prod'
    } else {
        Join-Path $PSScriptRoot '..\build\lua_burn'
    }
}
if (Test-Path $Dst) { Remove-Item $Dst -Recurse -Force }
New-Item -ItemType Directory -Path $Dst -Force | Out-Null

# ---- 排除清单 ----
# lbsLoc2.lua : LBS 定位, 4K。iot 在模块加载时就会 util.try 拉进来, 常驻 4K 堆;
#               采集/60 点用不到它(老协议的 locationWay 字段), prod 档省掉。
# bus\mon.lua : 嗅探/推断, 24K。**不排除** —— 它全程惰性加载(sniff 才 require),
#               不进 manual/platform 的堆。2026-12-03 实测脚本区还有 80K 余量,
#               没有理由为了脚本区砍掉产品功能。
$excludeList = @()
if ($Profile -eq 'prod') { $excludeList += @('lbsLoc2.lua') }
$excludeList += $Exclude
$excludeList = @($excludeList | Select-Object -Unique)
$excludedFiles = New-Object System.Collections.ArrayList
$stubFiles = New-Object System.Collections.ArrayList

# ---- 占位模块 ----
# 被排除的文件如果还被源码【静态 require】(pcall(require,"bus/mon") 这种字面量),
# LuaTools 的「合并」会直接报 "缺少 mon.lua 请添加" —— 它不管你是不是 pcall。
# 所以排除哪个文件, 就在快照里放一个同名空壳: 合并过得去, 运行时能力一律"不可用"。
# 空壳只在被 require 时才加载, 平时不占堆。
$STUBMAP = @{
    'bus\mon.lua' = 'bus_mon.lua'
    'lbsLoc2.lua' = 'lbsLoc2.lua'
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$srcTotal = 0
$dstTotal = 0
$alignTotal = 0
$stripped = 0

Get-ChildItem $Src -Recurse -Filter *.lua | ForEach-Object {
    $rel = $_.FullName.Substring($srcRoot.Length).TrimStart('\')
    if ($excludeList -contains $rel) {
        [void]$excludedFiles.Add(('{0} ({1} B)' -f $rel, $_.Length))
        return
    }
    $outFile = Join-Path $Dst $rel
    New-Item -ItemType Directory -Path (Split-Path $outFile) -Force | Out-Null

    $bytes = [System.IO.File]::ReadAllBytes($_.FullName)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }

    # 长字符串([[ / [=[ )里的行首缩进是【数据】, 剥了会改坏运行期的值。仓库目前没有
    # 这种写法, 但以后谁加了就得自动保留这个文件的缩进并吼一声, 而不是悄悄改坏。
    # 块注释的 --[[ 不算(它左边两个字符是 --) —— 这两种写法长得一样, 不区分就会
    # 把"带块注释的文件"整个当成有长字符串, 缩进一刀都剥不动。
    $longStr = $false
    foreach ($mm in [regex]::Matches($text, '\[=*\[')) {
        if ($mm.Index -lt 2 -or $text.Substring($mm.Index - 2, 2) -ne '--') { $longStr = $true; break }
    }
    if ($longStr) {
        Write-Host ("  !! {0}: 有长字符串, 这个文件保留缩进(多占脚本区)" -f $rel) -ForegroundColor Yellow
    }

    $lines = $text -split "`r?`n"
    $out = New-Object string[] $lines.Length
    $inBlock = $false
    $blockClose = ''
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $l = $lines[$i]
        $t = $l.Trim()
        if ($inBlock) {
            # 块注释内部: 整行清空; 若本行带块结束符, 结束后面的代码留下
            $ci = $t.IndexOf($blockClose)
            if ($ci -ge 0) {
                $after = $t.Substring($ci + $blockClose.Length)
                $out[$i] = if ($after.Trim() -ne '') { $after } else { '' }
                $inBlock = $false
            } else {
                $out[$i] = ''
            }
            continue
        }
        # 块注释开始: --[[ 或 --[==[ (开始行本身通常没有结束符)
        if ($t -match '^\s*--\[(=*)\[') {
            $blockClose = ']' + $Matches[1] + ']'
            $ci = $t.IndexOf($blockClose)
            if ($ci -ge 0) {
                $after = $t.Substring($ci + $blockClose.Length)
                $out[$i] = if ($after.Trim() -ne '') { $after } else { '' }
                $blockClose = ''
            } else {
                $out[$i] = ''
                $inBlock = $true
            }
            $stripped++
            continue
        }
        if ($t.StartsWith('--')) { $out[$i] = ''; $stripped++; continue }
        $out[$i] = $l
    }

    # 行首缩进对设备同样没有意义(运行时直接丢), 而它占 44.7KB —— 见文件头 ②。
    # 只动每行行首, 换行一个不删, 所以行号还是和源码对得上。
    if (-not $longStr) {
        for ($i = 0; $i -lt $out.Length; $i++) { $out[$i] = $out[$i] -replace '^[ \t]+', '' }
    }

    $res = [string]::Join("`r`n", $out)
    [System.IO.File]::WriteAllText($outFile, $res, $(if ($hasBom) { $utf8Bom } else { $utf8NoBom }))
    $dstLen = (Get-Item $outFile).Length
    $srcTotal += $_.Length
    $dstTotal += $dstLen
    # LuaTools 数的是【每个文件向上取整到 1KB】, 不是 raw 相加(见文件头 ①):
    # 上一版按 raw 报"余量 10475 字节", 工具却报 257kb 烧不进去 —— 取整浪费 10KB。
    $alignTotal += [math]::Ceiling($dstLen / 1kb) * 1kb
}

# ---- 给被排除、但源码里静态 require 的文件放空壳 ----
foreach ($rel in $excludeList) {
    if (-not $STUBMAP.ContainsKey($rel)) { continue }
    $stubSrc = Join-Path $PSScriptRoot ('stubs\' + $STUBMAP[$rel])
    if (-not (Test-Path $stubSrc)) { continue }
    $outFile = Join-Path $Dst $rel
    New-Item -ItemType Directory -Path (Split-Path $outFile) -Force | Out-Null
    Copy-Item $stubSrc $outFile -Force
    $len = (Get-Item $outFile).Length
    $dstTotal += $len
    $alignTotal += [math]::Ceiling($len / 1kb) * 1kb
    [void]$stubFiles.Add(('{0} ({1} B)' -f $rel, $len))
}
# 那 1 个块是工具自己多算的(两版快照都对号: 249K+1K 过 / 256K+1K 挂)
$toolTotal = $alignTotal + 1kb

Write-Host ("source firmware/: {0,7} bytes ({1} KB)" -f $srcTotal, [math]::Round($srcTotal / 1kb, 1))
Write-Host ("slim build    : {0,7} bytes ({1} KB)   {2} comment lines removed" -f $dstTotal, [math]::Round($dstTotal / 1kb, 1), $stripped)
Write-Host ("源码口径(上界): {0,7} bytes ({1} KB) = 每文件取整到 1K + 1K" -f $toolTotal, [math]::Round($toolTotal / 1kb, 1))
# 2026-12-03 真机校准: 源码 244KB 的 prod 快照, LuaTools「无调试信息」实测只占 174KB。
# 系数 0.71; 这里取 0.75 作保守上界。判超只看估算值(见文件头)。
$estCompiled = [math]::Ceiling($toolTotal * 0.75)
Write-Host ("估算编译后   : {0,7} bytes ({1} KB) = 上界 x 0.75 (实测系数 0.71)" -f $estCompiled, [math]::Round($estCompiled / 1kb, 1))
Write-Host ("profile       : {0}" -f $Profile)
if ($excludedFiles.Count -gt 0) {
    Write-Host "excluded      :"
    foreach ($x in $excludedFiles) { Write-Host ("                - {0}" -f $x) }
}
if ($stubFiles.Count -gt 0) {
    Write-Host "stub (占位)   :"
    foreach ($x in $stubFiles) { Write-Host ("                + {0}" -f $x) }
}
Write-Host ("script area   :      262144 bytes (256 KB) max")
Write-Host ("!! 调试信息必须选「无调试信息」: 仅变量名 +51K 脚本且吃掉 ~22K 堆; 仅行号 268K 合并失败")
if ($estCompiled -gt 262144) {
    Write-Host "!! 估算值仍超 256KB - 真的该删代码了" -ForegroundColor Red
    exit 1
} else {
    Write-Host ("FREE(估算)    : {0} bytes ({1} KB)  [按 上界x0.75]" -f (262144 - $estCompiled),
        [math]::Round((262144 - $estCompiled) / 1kb, 1)) -ForegroundColor Green
}
Write-Host ""
Write-Host ("Burn from: {0}" -f (Resolve-Path $Dst).Path) -ForegroundColor Cyan

# ---- 同步 LuaTools 工程清单 (2026-12-03) ----
# LuaTools 把工程的【文件清单】存在 <LuaTools>\project\*.ini 里, 按目录分节,
# 合并时按那份清单找文件 —— 它【不扫描目录】。所以快照一改(删文件/加文件/改名),
#   ini 不同步就会出两种事:
#     ① 清单里有快照已经删掉的文件 -> "合并失败: 文件 xxx 不存在"
#     ② 快照里新加的文件清单里没有 -> 新模块【没烧进去】, 烧出来是旧版(不报错!)
# prep_burn 每次都会重出快照, 所以顺手把清单同步了。
$sync = Join-Path $PSScriptRoot 'sync_luatools_ini.ps1'
if (Test-Path $sync) {
    Write-Host ""
    Write-Host "sync LuaTools 工程清单:" -ForegroundColor Cyan
    try {
        & $sync -Snapshot $Dst
    } catch {
        Write-Host ("  (同步失败: {0} —— 烧之前手动跑一次 tools\sync_luatools_ini.ps1)" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

# ---- 新鲜度戳 (2026-10): build\lua_burn\ 是【快照】, 改了源码不重跑就烧的是旧版。
#   烧错过一次(烧了修 OOM 之前的版本, 设备照样崩), 所以在 build/ 下留一份戳:
#   记录【本次生成时的 git HEAD + 源码大小 + 生成时间】。烧之前对着戳确认一下。
$stamp = Join-Path (Split-Path $Dst -Parent) ((Split-Path $Dst -Leaf) + '.stamp.txt')
$head = 'n/a'
try { $head = (git rev-parse --short HEAD 2>$null) } catch { }
$srcBytes = (Get-ChildItem $Src -Recurse -Filter *.lua | Measure-Object -Property Length -Sum).Sum
@(
  "生成时间 : " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
  "profile  : $Profile"
  "排除     : " + $(if ($excludedFiles.Count -gt 0) { $excludedFiles -join '; ' } else { '(无)' })
  "占位     : " + $(if ($stubFiles.Count -gt 0) { $stubFiles -join '; ' } else { '(无)' })
  "git HEAD : $head"
  "源码大小 : $srcBytes 字节"
  "瘦身版   : $dstTotal 字节 (raw 相加)"
  "源码口径 : $toolTotal 字节 (上界, 每文件取整到 1K + 1K)"
  "估算编译 : $estCompiled 字节 / 上限 262144 —— 余量 " + (262144 - $estCompiled) +
      " 字节 (上界x0.75; 2026-12-03 真机: 源码244K -> 无调试信息 174K)"
  "调试信息 : 必须选「无调试信息」(仅变量名 +51K 脚本 & -22K 堆; 仅行号 268K 合并失败)"
  "烧之前请确认这行 HEAD 与你期望的一致 —— 快照不重跑就是旧版!"
) | Set-Content -Path $stamp -Encoding UTF8
Write-Host ("stamp    : {0}" -f $stamp) -ForegroundColor Cyan
Write-Host ("HEAD     : {0}   (烧之前拿这个对一下)" -f $head) -ForegroundColor Cyan
