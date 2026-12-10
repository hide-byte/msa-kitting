#Requires -Version 5.1
<#
.SYNOPSIS
  選んだ拠点のプリンター／FAX ドライバーをダウンロードし、インストーラを 1 つずつ起動する。

.DESCRIPTION
  メーカー（Canon / Brother）のインストーラにはサイレント実行の公式手段が無いため、
  ダウンロードと起動まではスクリプトが行い、画面のクリックは人が行う。
  インストーラごとに「終わったら Enter」で次へ進む（自己展開型は展開後に別プロセスで
  セットアップが開くため、プロセス終了の待機だけでは完了を判定できない）。

.PARAMETER ConfigPath
  printers.json のパス

.PARAMETER Sites
  拠点キーの配列（honsha / kaken）。空なら何もしない
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ConfigPath,
    [string[]]$Sites = @()
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
if (-not (Get-Variable -Name MSA_KITTING_MANUAL -Scope Global -ErrorAction SilentlyContinue)) {
    $global:MSA_KITTING_MANUAL = @()
}

if ($Sites.Count -eq 0) {
    Write-Host '[SKIP] プリンターは「設定しない」が選ばれました' -ForegroundColor Gray
    return
}
if (-not (Test-Path $ConfigPath)) {
    throw "設定ファイルが見つかりません: $ConfigPath"
}

$config = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$dir = 'C:\msa-kitting\drivers'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

# まず全部ダウンロード（数分かかる）
$queue = @()
foreach ($key in $Sites) {
    $site = $config.sites.$key
    if (-not $site) { Write-Host "  [WARN] 不明な拠点: $key" -ForegroundColor Yellow; continue }
    foreach ($d in @($site.drivers)) {
        $file = Join-Path $dir (Split-Path ([Uri]$d.url).AbsolutePath -Leaf)
        Write-Host "ダウンロード中: $($d.name)（$($site.label)）" -ForegroundColor Gray
        if (-not (Test-Path $file)) {
            try {
                Invoke-WebRequest -Uri $d.url -OutFile $file -UseBasicParsing -ErrorAction Stop
            } catch {
                Write-Host "  [WARN] ダウンロード失敗: $_" -ForegroundColor Yellow
                $global:MSA_KITTING_MANUAL += "$($d.name): Edge で $($d.page) を開いてダウンロード → 実行"
                continue
            }
        }
        $queue += [PSCustomObject]@{ Driver = $d; File = $file; Site = $site.label }
    }
}

if ($queue.Count -eq 0) { return }

Write-Host ''
Write-Host '════════════════════════════════════════════' -ForegroundColor Cyan
Write-Host '  ここから画面の操作が必要です（プリンターの設定）' -ForegroundColor Cyan
Write-Host '════════════════════════════════════════════' -ForegroundColor Cyan
Write-Host "  プリンター／FAX のインストーラを $($queue.Count) つ順番に開きます。" -ForegroundColor Cyan
Write-Host '  開いた画面の指示に従ってクリックし、終わったらこの黒い画面に戻って Enter を押してください。' -ForegroundColor Cyan

$i = 0
foreach ($q in $queue) {
    $i++
    Write-Host ''
    Write-Host "[$i/$($queue.Count)] $($q.Driver.name)（$($q.Site)）" -ForegroundColor White
    Write-Host "  やること: $($q.Driver.howto)" -ForegroundColor Yellow
    try {
        Start-Process -FilePath $q.File -Wait -ErrorAction Stop
    } catch {
        Write-Host "  [WARN] インストーラを開けませんでした: $_" -ForegroundColor Yellow
    }
    $ans = Read-Host '  インストールが終わったら Enter（うまくいかなかった場合は n を入力して Enter）'
    if ($ans -match '^[nNｎＮ]') {
        $global:MSA_KITTING_MANUAL += "$($q.Driver.name): うまくいかなかったと入力あり。hide さんに連絡（ファイルは $($q.File)）"
        Write-Host '  記録しました。最後の画面に表示します' -ForegroundColor Gray
    } else {
        Write-Host "  [OK] $($q.Driver.name)" -ForegroundColor Green
    }
}
