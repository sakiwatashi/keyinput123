# Restart-Pime 必須據實回報。
#
# 這支測試來自一次真實事故：控制台與診斷腳本以 Stop-Process + Start-Process
# 重啟 PIME，然後不檢查就回報「已重啟」。PIMELauncher 啟動失敗時使用者的
# 輸入法就此消失，畫面上卻顯示成功，診斷因此往完全錯誤的方向走了很久 ——
# 使用者以為自己「卡在英文」，實際上輸入法根本沒有在跑。
#
# 唯一重要的性質：**行程沒活著就不准回報成功。**
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path (Join-Path $root "control_panel") "restart_pime.ps1")

$failures = New-Object System.Collections.Generic.List[string]
function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) { $failures.Add($message) }
}

# 1. 啟動器路徑不存在。
$ran = @{ Count = 0 }
$missing = Restart-Pime -LauncherPath (Join-Path $env:TEMP "no-such-launcher.exe") `
    -WhileStopped { $ran.Count++ }.GetNewClosure()
Assert-True (-not $missing.Success) "找不到啟動器時不該回報成功"
Assert-True ([bool]$missing.Message) "失敗時必須有訊息"
# 「清除自動完成紀錄」靠這個在 PIME 停下時刪檔；沒跑的話檔案根本沒被刪。
Assert-True ($ran.Count -eq 1) "找不到啟動器時 -WhileStopped 也要執行一次，實際 $($ran.Count) 次"

# 2. 啟動器存在，但一啟動就結束 —— 正是實際發生的情況。
$compiler = Join-Path $env:WINDIR (Join-Path "Microsoft.NET" (Join-Path "Framework" (Join-Path "v4.0.30319" "csc.exe")))
if (Test-Path -LiteralPath $compiler) {
    $fake = Join-Path $env:TEMP "PIMELauncher.exe"
    $stub = Join-Path $env:TEMP "restart_pime_stub.cs"
    'public class Stub { public static int Main(string[] a) { return 0; } }' |
        Set-Content -LiteralPath $stub -Encoding UTF8
    try {
        & $compiler /nologo /target:exe /out:"$fake" "$stub" | Out-Null
        $stopped = @{ Count = 0 }
        $result = Restart-Pime -LauncherPath $fake -WhileStopped { $stopped.Count++ }.GetNewClosure()
        Assert-True ($stopped.Count -eq 1) "停下 PIME 之後 -WhileStopped 要執行一次，實際 $($stopped.Count) 次"
        Assert-True (-not $result.Success) `
            "啟動後立刻結束的啟動器被回報成功了：$($result.Message)"
        Assert-True ($result.Message -match "重新開機") `
            "失敗訊息應告訴使用者怎麼復原，實際是：$($result.Message)"
    }
    finally {
        Remove-Item -LiteralPath $fake -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $stub -Force -ErrorAction SilentlyContinue
    }

    # 2b. PIME v2 偵測與相容路徑：存在 backends.json 或 2.x version.txt 時走 v2 路徑。
    $v2Dir = Join-Path $env:TEMP ("pime-v2-smoke-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $v2Dir -Force | Out-Null
    $v2Fake = Join-Path $v2Dir "PIMELauncher.exe"
    $v2Stub = Join-Path $v2Dir "restart_pime_v2_stub.cs"
    'public class Stub { public static int Main(string[] a) { return 1; } }' |
        Set-Content -LiteralPath $v2Stub -Encoding UTF8
    try {
        & $compiler /nologo /target:exe /out:"$v2Fake" "$v2Stub" | Out-Null
        Assert-True (-not (Test-PimeV2Launcher -LauncherPath $v2Fake)) `
            "沒有 backends.json 或 version.txt 時不該判為 v2"

        [IO.File]::WriteAllText((Join-Path $v2Dir "version.txt"), "2.0.0-beta6", (New-Object Text.UTF8Encoding($false)))
        Assert-True (Test-PimeV2Launcher -LauncherPath $v2Fake) `
            "version.txt 為 2.0.0-beta6 時應判為 v2"

        Remove-Item -LiteralPath (Join-Path $v2Dir "version.txt") -Force
        [IO.File]::WriteAllText((Join-Path $v2Dir "backends.json"), "[]", (New-Object Text.UTF8Encoding($false)))
        Assert-True (Test-PimeV2Launcher -LauncherPath $v2Fake) `
            "存在 backends.json 時應判為 v2"

        $v2Stopped = @{ Count = 0 }
        $v2Result = Restart-Pime -LauncherPath $v2Fake -WhileStopped { $v2Stopped.Count++ }.GetNewClosure()
        Assert-True ($v2Stopped.Count -eq 1) "v2 停下後 -WhileStopped 要執行一次，實際 $($v2Stopped.Count) 次"
        Assert-True (-not $v2Result.Success) "v2 啟動後立刻結束的啟動器被回報成功了：$($v2Result.Message)"
        Assert-True ($v2Result.Message -match "重新開機") "v2 失敗訊息應告訴使用者怎麼復原，實際是：$($v2Result.Message)"

        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            Assert-True ($v2Result.Message -match "結束碼 1") `
                "非提權下 v2 啟動器以結束碼 1 退出時應顯示結束碼，實際是：$($v2Result.Message)"
        }
    }
    finally {
        Remove-Item -LiteralPath $v2Dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
else {
    Write-Output "略過假啟動器測試：找不到 csc.exe"
}

# 3. 控制台模組一律經由 Context.RestartPime，不得自己 Stop/Start。
$moduleDirectory = Join-Path (Join-Path $root "control_panel") "modules"
foreach ($module in Get-ChildItem -LiteralPath $moduleDirectory -Filter *.ps1 -File) {
    $text = [IO.File]::ReadAllText($module.FullName)
    Assert-True ($text -notmatch "Stop-Process[^\r\n]*PIMELauncher") `
        "$($module.Name) 直接砍 PIMELauncher，應改用 Context.RestartPime"
    Assert-True ($text -notmatch "Start-Process[^\r\n]*LauncherPath") `
        "$($module.Name) 自己啟動 PIMELauncher 而不驗證，應改用 Context.RestartPime"
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Output "FAIL: $failure" }
    throw "restart_pime_smoke 有 $($failures.Count) 項失敗。"
}
Write-Output "PASS: 重啟失敗會據實回報，控制台模組不自行重啟 PIME"
