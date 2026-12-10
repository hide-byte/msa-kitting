#Requires -Version 5.1
<#
.SYNOPSIS
  アプリを一括インストールする（winget → 失敗時はメーカー配布の直接ダウンロードに切り替え）。

.DESCRIPTION
  - winget が無い／壊れている場合は App Installer の再登録を試みる
  - 既にインストール済のものはスキップ（再実行しても安全）
  - winget で入らなかったアプリは apps.json の direct（メーカー公式の直接ダウンロード）で再試行
  - それでも入らなかったものは、required=true なら失敗扱い、そうでなければ
    $global:MSA_KITTING_MANUAL に手動手順を積み、setup.ps1 の完了画面で案内する

  Windows PowerShell 5.1 で $ErrorActionPreference='Stop' のまま外部コマンドの
  stderr を 2>&1 で受けると NativeCommandError 例外になるため、本モジュールは
  'Continue' で動かし、失敗判定は明示的に行う。

  常に --source winget を指定する（Microsoft Store ソースは証明書ピン留めで
  SSL 検査のあるネットワークだと 0x8A15005E になるため使わない）。

.PARAMETER ConfigPath
  apps.json のパス。各アプリの項目:
    id                 winget ID（省略可。省略時は direct のみ）
    name               表示名
    required           true なら入らなかった時に失敗扱い
    only_manufacturer  このメーカーの PC にだけ入れる（例: "Dell"）
    detect_paths       インストール済み判定に使うパス（環境変数可）
    direct             { "type": "msi"|"exe"|"zip-exe", "url": "...", "args": "..." }
    manual             自動で入らなかった時に画面に出す手動手順
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ConfigPath
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest の進捗表示は 5.1 で極端に遅くなるため消す
if (-not (Get-Variable -Name MSA_KITTING_MANUAL -Scope Global -ErrorAction SilentlyContinue)) {
    $global:MSA_KITTING_MANUAL = @()
}
$downloadDir = 'C:\msa-kitting\downloads'

function Test-WingetAvailable {
    return [bool](Get-Command winget -ErrorAction SilentlyContinue)
}

function Test-WingetInstalled {
    param([string]$Id)
    if (-not $Id) { return $false }
    $out = & winget list --id $Id --exact --source winget --accept-source-agreements 2>$null | Out-String
    return ($out -match [regex]::Escape($Id))
}

function Test-DetectPaths {
    param($App)
    foreach ($p in @($App.detect_paths)) {
        if (-not $p) { continue }
        $expanded = [Environment]::ExpandEnvironmentVariables($p)
        if (Test-Path $expanded) { return $true }
    }
    return $false
}

function Test-AppPresent {
    param($App)
    return ((Test-DetectPaths -App $App) -or (Test-WingetInstalled -Id $App.id))
}

function Install-Direct {
    param($App)
    $spec = $App.direct
    if (-not (Test-Path $downloadDir)) { New-Item -ItemType Directory -Path $downloadDir -Force | Out-Null }
    $fileName = Split-Path ([Uri]$spec.url).AbsolutePath -Leaf
    $file = Join-Path $downloadDir $fileName
    Write-Host "  メーカー配布のファイルを直接ダウンロードします: $fileName" -ForegroundColor Gray
    try {
        Invoke-WebRequest -Uri $spec.url -OutFile $file -UseBasicParsing -ErrorAction Stop
    } catch {
        Write-Host "  [WARN] ダウンロード失敗: $_" -ForegroundColor Yellow
        return
    }
    try {
        switch ($spec.type) {
            'msi' {
                $p = Start-Process msiexec.exe -ArgumentList "/i `"$file`" /qn /norestart" -Wait -PassThru -ErrorAction Stop
                Write-Host "  msiexec 終了コード: $($p.ExitCode)" -ForegroundColor Gray
            }
            'exe' {
                $p = Start-Process $file -ArgumentList $spec.args -Wait -PassThru -ErrorAction Stop
                Write-Host "  インストーラ終了コード: $($p.ExitCode)" -ForegroundColor Gray
            }
            'zip-exe' {
                $x = Join-Path $downloadDir ([IO.Path]::GetFileNameWithoutExtension($fileName))
                if (Test-Path $x) { Remove-Item -Recurse -Force $x }
                Expand-Archive -Path $file -DestinationPath $x -Force
                $exe = Get-ChildItem -Path $x -Recurse -Filter *.exe | Select-Object -First 1
                if (-not $exe) { Write-Host '  [WARN] 展開後に exe が見つかりません' -ForegroundColor Yellow; return }
                $p = Start-Process $exe.FullName -ArgumentList $spec.args -Wait -PassThru -ErrorAction Stop
                Write-Host "  インストーラ終了コード: $($p.ExitCode)" -ForegroundColor Gray
            }
            default { Write-Host "  [WARN] 未対応の type: $($spec.type)" -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "  [WARN] インストーラ実行に失敗: $_" -ForegroundColor Yellow
    }
}

# ──────────────────────────────────────────────
# winget 存在確認（＋自動修復）
# ──────────────────────────────────────────────
if (-not (Test-WingetAvailable)) {
    Write-Host '[WARN] winget が見つかりません。App Installer の再登録を試みます...' -ForegroundColor Yellow
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop
        Start-Sleep -Seconds 3
    } catch {
        Write-Host "  再登録に失敗: $_" -ForegroundColor Yellow
    }
}
$hasWinget = Test-WingetAvailable
if ($hasWinget) {
    Write-Host 'winget のパッケージ情報を更新中...' -ForegroundColor Gray
    & winget source update --name winget --disable-interactivity 2>$null | Out-Null
} else {
    Write-Host '[WARN] winget が使えないため、直接ダウンロードできるアプリだけ入れます' -ForegroundColor Yellow
}

if (-not (Test-Path $ConfigPath)) {
    throw "設定ファイルが見つかりません: $ConfigPath"
}

$config = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$apps = @($config.apps)
if ($apps.Count -eq 0) {
    Write-Host '[SKIP] apps.json に対象アプリがありません'
    return
}
Write-Host "対象アプリ数: $($apps.Count)"

# メーカー判定（only_manufacturer 用。Dell Command Update を Lenovo に入れない等）
$manufacturer = ''
try { $manufacturer = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).Manufacturer } catch { }
Write-Host "メーカー: $manufacturer" -ForegroundColor Gray

$failed = @()
foreach ($app in $apps) {
    $id = $app.id
    $name = $app.name
    Write-Host ''
    Write-Host "→ $name $(if ($id) { "($id)" })" -ForegroundColor White

    if ($app.only_manufacturer -and ($manufacturer -notlike "*$($app.only_manufacturer)*")) {
        Write-Host "  [SKIP] このメーカーの PC では不要（対象: $($app.only_manufacturer)）" -ForegroundColor Gray
        continue
    }

    if (Test-AppPresent -App $app) {
        Write-Host '  [SKIP] 既にインストール済' -ForegroundColor Gray
        continue
    }

    $ok = $false
    if ($id -and $hasWinget) {
        # 2>&1 | Out-Host: winget のメッセージを画面と transcript ログの両方に残す（失敗時の切り分け用）
        & winget install --id $id --exact --silent --source winget `
            --accept-package-agreements --accept-source-agreements `
            --disable-interactivity 2>&1 | Out-Host
        $code = $LASTEXITCODE
        $ok = ($code -eq 0) -or (Test-AppPresent -App $app)
        if (-not $ok) { Write-Host "  [WARN] winget で入りませんでした (exit code: $code)" -ForegroundColor Yellow }
    }

    if (-not $ok -and $app.direct) {
        Install-Direct -App $app
        $ok = Test-AppPresent -App $app
    }

    if ($ok) {
        Write-Host "  [OK] $name インストール完了" -ForegroundColor Green
    } elseif ($app.required -eq $true) {
        Write-Host "  [ERROR] $name が入りませんでした（必須）" -ForegroundColor Red
        $failed += $app
    } else {
        Write-Host "  [手動対応] $name は自動で入りませんでした。最後の画面の手順で手動インストールしてください" -ForegroundColor Yellow
        $global:MSA_KITTING_MANUAL += "${name}: $($app.manual)"
    }
}

if ($failed.Count -gt 0) {
    $names = ($failed | ForEach-Object { $_.name }) -join ', '
    throw "必須アプリのインストールに失敗: $names"
}
