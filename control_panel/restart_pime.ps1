# 重啟 PIME，並且據實回報結果。
#
# 這支存在的原因是一次真實事故：控制台與診斷腳本原本以
# Stop-Process + Start-Process 重啟 PIME，然後**不檢查**就回報「已重啟」。
# PIMELauncher 啟動失敗時（實測結束碼 0xC0000409，Windows 錯誤報告裡什麼
# 都沒有）使用者的輸入法就此消失，而畫面上顯示的是成功。使用者以為自己
# 「卡在英文」，實際上輸入法根本沒在跑，診斷因此往完全錯誤的方向走了很久。
#
# 規則：
#   1. 用 /quit 請它自己收工，不要 Stop-Process 硬砍
#   2. 啟動之後一定要確認行程真的還活著
#   3. 沒起來就明講，並告訴使用者重開機——PIMELauncher 登記在
#      HKLM\...\Run，登入時本來就會自動啟動，那是它被支援的路徑

function Test-PimeV2Launcher {
    <#
        .SYNOPSIS
        判斷指定的 PIMELauncher.exe 是否屬於 PIME v2（Rust 雙行程架構）。
        v2 目錄下含有 backends.json 或 2.x 的 version.txt；v1.3 則無。
    #>
    param([string]$LauncherPath)

    if (-not $LauncherPath) { return $false }
    $pimeRoot = Split-Path -Parent $LauncherPath
    if (-not $pimeRoot) { return $false }

    $backendsJson = Join-Path $pimeRoot "backends.json"
    if (Test-Path -LiteralPath $backendsJson) { return $true }

    $versionFile = Join-Path $pimeRoot "version.txt"
    if (Test-Path -LiteralPath $versionFile) {
        try {
            $version = (Get-Content -LiteralPath $versionFile -Raw -Encoding UTF8).Trim()
            if ($version -match '^2\.') { return $true }
        }
        catch { }
    }

    return $false
}

function Restart-Pime {
    <#
        .SYNOPSIS
        重啟 PIME（相容 v1.3 與 v2.0.0-beta6），回傳 @{ Success = [bool]; Message = [string] }。
        呼叫端必須把 Message 顯示出來，不要自己編一句「已重啟」。
    #>
    param(
        [string]$LauncherPath,
        # PIME 停下之後、重新啟動之前要做的事。用來刪除輸入法會從記憶體寫回的
        # 檔案：先刪再重啟的話，輸入法收工時可能把舊資料又寫回去，等於沒刪。
        [scriptblock]$WhileStopped
    )

    if (-not $LauncherPath -or -not (Test-Path -LiteralPath $LauncherPath)) {
        if ($WhileStopped) { & $WhileStopped }
        return @{
            Success = $false
            Message = "找不到 PIMELauncher.exe，設定要等下次重新啟動 PIME 才會生效。"
        }
    }

    $isV2 = Test-PimeV2Launcher -LauncherPath $LauncherPath
    $targetPath = [IO.Path]::GetFullPath($LauncherPath)
    # 依執行檔路徑比對，既可涵蓋 PIME v2 的監看行程與 /worker 子行程，
    # 也不會誤判測試用或不同目錄下的同名行程。
    $getMatchingProcesses = {
        @(Get-Process -Name "PIMELauncher" -ErrorAction Ignore | Where-Object {
            try {
                if (-not $_.Path) { return $true }
                [string]::Equals(
                    [IO.Path]::GetFullPath($_.Path),
                    $targetPath,
                    [StringComparison]::OrdinalIgnoreCase
                )
            }
            catch {
                $true
            }
        })
    }

    if ($isV2) {
        $existing = & $getMatchingProcesses
        if ($existing.Count -gt 0) {
            # PIME v2 的 /quit 是非同步具名事件，返回不代表舊行程已退出。
            try {
                Start-Process -FilePath $LauncherPath -ArgumentList "/quit" -Wait -ErrorAction Stop
            }
            catch {
                # 已經沒在跑也算數，繼續往下確認。
            }

            $deadline = (Get-Date).AddSeconds(8)
            while ((Get-Date) -lt $deadline) {
                $existing = & $getMatchingProcesses
                if ($existing.Count -eq 0) { break }
                Start-Sleep -Milliseconds 200
            }

            if ($existing.Count -gt 0) {
                $ids = ($existing | ForEach-Object { $_.Id }) -join "、"
                return @{
                    Success = $false
                    Message = ("舊的 PIMELauncher 尚未在 8 秒內結束（PID $ids），" +
                               "已取消重新啟動以避免互斥鎖衝突。請稍候再試，或重新開機。")
                }
            }
        }
    }
    else {
        # PIME v1.x 原有行為：/quit 讓它自己關閉具名管道並收拾狀態，最多等 5 秒。
        try {
            Start-Process -FilePath $LauncherPath -ArgumentList "/quit" -Wait -ErrorAction Stop
        }
        catch {
            # 已經沒在跑也算數，繼續往下啟動。
        }
        $deadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $deadline -and (& $getMatchingProcesses).Count -gt 0) {
            Start-Sleep -Milliseconds 200
        }
    }

    if ($WhileStopped) { & $WhileStopped }

    if ($isV2) {
        # PIME v2 使用手動重置事件 Local\PIMELauncher2_QuitEvent_<使用者> 通知關閉，
        # 舊行程剛退出時稍候片刻，避免新行程在核心回收控制代碼前讀到殘留訊號而秒退。
        Start-Sleep -Milliseconds 400
    }

    $useExplorerLaunch = $false
    if ($isV2) {
        try {
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = [Security.Principal.WindowsPrincipal]::new($identity)
            $useExplorerLaunch = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        }
        catch {
            $useExplorerLaunch = $false
        }
    }

    try {
        if ($useExplorerLaunch) {
            # 提權狀態下改由 explorer.exe 啟動，避免 PIME v2 以管理員身分建立
            # %APPDATA%\PIME 目錄導致一般權限工作階段無法讀寫。
            Start-Process -FilePath "explorer.exe" -ArgumentList ('"' + $LauncherPath + '"') -ErrorAction Stop | Out-Null
            $process = $null
        }
        else {
            $process = Start-Process -FilePath $LauncherPath -PassThru -ErrorAction Stop
        }
    }
    catch {
        return @{
            Success = $false
            Message = "PIMELauncher 無法啟動：$($_.Exception.Message)。請重新開機——它登記在系統的自動啟動項，登入時會自己起來。"
        }
    }

    # 關鍵的一步。啟動指令成功不等於行程活著。
    #
    # 盯著 Start-Process 回傳的那個行程，而不是只用名稱去找：同名的別的行程會
    # 讓判斷失準。也不能一看到它還在就算過關 —— 程式啟動本來就要幾百毫秒，
    # 太早看一定是活的。實測崩潰的 PIMELauncher 在兩秒內就結束，所以等滿再看。
    Start-Sleep -Seconds 2
    if ($null -ne $process) {
        $process.Refresh()
        if (-not $process.HasExited) {
            return @{ Success = $true; Message = "PIME 已重啟。" }
        }
        $exitCode = $process.ExitCode
        $reason = if ($isV2 -and $exitCode -eq 1) {
            "（結束碼 1，可能是另一個 PIMELauncher 實例仍佔用互斥鎖）"
        }
        elseif ($isV2) {
            "（結束碼 $exitCode）"
        }
        else {
            ""
        }
        return @{
            Success = $false
            Message = ("PIMELauncher 啟動後立刻結束$reason，輸入法目前沒有在執行。" +
                       "請重新開機——它登記在系統的自動啟動項，登入時會自己起來。" +
                       "（若此電腦有防作弊軟體常駐，它可能正在阻擋這個行程。）")
        }
    }

    if ((& $getMatchingProcesses).Count -gt 0) {
        return @{ Success = $true; Message = "PIME 已重啟。" }
    }

    return @{
        Success = $false
        Message = ("PIMELauncher 啟動後立刻結束，輸入法目前沒有在執行。" +
                   "請重新開機——它登記在系統的自動啟動項，登入時會自己起來。" +
                   "（若此電腦有防作弊軟體常駐，它可能正在阻擋這個行程。）")
    }
}
