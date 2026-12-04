param(
    [Parameter(Mandatory=$true)][string]$EngineDir,
    [Parameter(Mandatory=$true)][string]$ConfigPath,
    [Parameter(Mandatory=$true)][string]$DataRoot,
    [Parameter(Mandatory=$true)][string]$StatusPath,
    [Parameter(Mandatory=$true)][string]$LogPath,
    [Parameter(Mandatory=$true)][string]$ErrorLogPath,
    [Parameter(Mandatory=$true)][string]$PidPath
)
$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$script:Sequence = 0

function Write-ConnectState([string]$Status, [string]$Log, [bool]$Done=$false, [string]$ErrorMessage=$null, [int]$ProcessId=0) {
    $script:Sequence++
    $payload = [ordered]@{ Sequence=$script:Sequence; Status=$Status; Log=$Log; Done=$Done; Error=$ErrorMessage; Pid=$ProcessId }
    $tempPath = $StatusPath + '.tmp'
    $json = $payload | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($tempPath,$json,(New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tempPath -Destination $StatusPath -Force
}

function Normalize-ConfigUtf8NoBom([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "فایل تنظیمات پیدا نشد: $Path"
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $offset = 0
    $encoding = [System.Text.Encoding]::UTF8
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $offset = 3
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $encoding = [System.Text.Encoding]::Unicode
        $offset = 2
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $encoding = [System.Text.Encoding]::BigEndianUnicode
        $offset = 2
    }
    $text = $encoding.GetString($bytes, $offset, $bytes.Length - $offset)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) {
        $text = $text.Substring(1)
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $text, $utf8NoBom)
    if ((Get-Item -LiteralPath $Path).Length -eq 0) {
        throw 'فایل تنظیمات خالی است.'
    }
}

function Get-OrInstallSingBox {
    $engine = Join-Path $EngineDir 'sing-box.exe'
    if (Test-Path $engine) { return $engine }
    Write-ConnectState 'در حال دریافت هستهٔ تونل...' 'هستهٔ رسمی sing-box نصب نیست؛ دانلود در پس‌زمینه شروع شد.'
    $zip = Join-Path $DataRoot 'sing-box-windows-amd64.zip'
    $urls = @(
        'https://github.com/SagerNet/sing-box/releases/download/v1.14.7/sing-box-1.14.7-windows-amd64.zip',
        'https://dl.sing-box.org/releases/latest/sing-box-1.14.7-windows-amd64.zip'
    )
    $downloaded = $false
    foreach ($url in $urls) {
        try {
            Write-ConnectState 'در حال دریافت هستهٔ تونل...' "دریافت sing-box از منبع رسمی: $url"
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 180
            if ((Get-Item $zip).Length -gt 5000000) { $downloaded = $true; break }
        } catch { Write-ConnectState 'تلاش برای منبع بعدی دانلود...' ('این منبع ناموفق بود: ' + $_.Exception.Message) }
    }
    if (-not $downloaded) { throw 'دانلود sing-box انجام نشد. دسترسی اینترنت و GitHub را بررسی کن.' }
    $extract = Join-Path $EngineDir 'extract'
    if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
    Expand-Archive -Path $zip -DestinationPath $extract -Force
    $found = Get-ChildItem -Path $extract -Filter 'sing-box.exe' -Recurse | Select-Object -First 1
    if (-not $found) { throw 'فایل sing-box.exe در بستهٔ رسمی پیدا نشد.' }
    Copy-Item $found.FullName $engine -Force
    Get-ChildItem -Path $found.Directory.FullName -File | Where-Object { $_.Name -ne 'sing-box.exe' } | ForEach-Object { Copy-Item $_.FullName $EngineDir -Force }
    Remove-Item $extract -Recurse -Force
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    Write-ConnectState 'هسته نصب شد؛ در حال بررسی پیکربندی...' 'دانلود و نصب sing-box کامل شد.'
    return $engine
}

$proc = $null
try {
    Write-ConnectState 'در حال آماده‌سازی تونل...' 'فرایند اتصال در پس‌زمینه اجرا می‌شود؛ پنجره قفل نمی‌شود.'
    $engine = Get-OrInstallSingBox
    Write-ConnectState 'در حال اعتبارسنجی پیکربندی...' 'پاک‌سازی BOM و بررسی فایل JSON...'
    Normalize-ConfigUtf8NoBom -Path $ConfigPath
    $checkOutput = & $engine check -c $ConfigPath 2>&1
    $checkCode = $LASTEXITCODE
    if ($checkCode -ne 0) { throw ('پیکربندی sing-box نامعتبر است: ' + ($checkOutput | Out-String)) }
    if (Test-Path $LogPath) { Remove-Item $LogPath -Force }
    if (Test-Path $ErrorLogPath) { Remove-Item $ErrorLogPath -Force }
    $argLine = 'run -c "' + $ConfigPath + '"'
    $proc = Start-Process -FilePath $engine -ArgumentList $argLine -PassThru -WindowStyle Hidden -RedirectStandardOutput $LogPath -RedirectStandardError $ErrorLogPath
    Set-Content -Path $PidPath -Value $proc.Id -Encoding ASCII
    Write-ConnectState 'در حال فعال‌سازی رابط TUN...' 'هسته اجرا شد؛ منتظر ایجاد رابط شبکه هستیم.'
    Start-Sleep -Seconds 3
    $proc.Refresh()
    if ($proc.HasExited) {
        $err = if (Test-Path $ErrorLogPath) { Get-Content $ErrorLogPath -Raw } else { 'بدون جزئیات خطا' }
        throw "هستهٔ تونل اجرا نشد: $err"
    }
    # End-to-end check through the newly installed Windows TUN route (no explicit proxy).
    # This differentiates a running TUN from an actual YouTube-capable path.
    $youtubeStatus = 'آزمایش YouTube پس از فعال‌شدن TUN انجام نشد.'
    $curlCmd = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if ($curlCmd) {
        $ytErrPath = [System.IO.Path]::GetTempFileName()
        try {
            $ytArgs = @('--silent','--show-error','--noproxy','*','--connect-timeout','5','--max-time','12','--output','NUL','--write-out','http=%{http_code};remote=%{remote_ip}','https://www.youtube.com/generate_204')
            $ytOutput = & $curlCmd.Source @ytArgs 2> $ytErrPath
            $ytExit = $LASTEXITCODE
            $ytErr = ''
            try { $ytErr = [System.IO.File]::ReadAllText($ytErrPath).Trim() } catch {}
            $ytText = if ($null -ne $ytOutput) { (@($ytOutput | ForEach-Object { [string]$_ }) -join '') } else { '' }
            $ytMatch = [regex]::Match([string]$ytText,'http=(\d+);remote=(.*)')
            if ($ytExit -eq 0 -and $ytMatch.Success -and [int]$ytMatch.Groups[1].Value -ge 200 -and [int]$ytMatch.Groups[1].Value -lt 400) {
                $youtubeStatus = "آزمایش YouTube از داخل TUN موفق بود؛ HTTP $($ytMatch.Groups[1].Value)، IP مقصد $($ytMatch.Groups[2].Value)."
            } else {
                $youtubeStatus = if ($ytErr) { "TUN فعال است، اما آزمایش YouTube شکست خورد: $ytErr" } else { "TUN فعال است، اما YouTube پاسخ معتبر نداد (curl=$ytExit، خروجی=$ytText)." }
            }
        } finally { try { Remove-Item -LiteralPath $ytErrPath -Force -ErrorAction SilentlyContinue } catch {} }
    } else {
        $youtubeStatus = 'TUN فعال است، اما curl.exe برای آزمایش YouTube پیدا نشد.'
    }
    Write-ConnectState 'تونل سراسری فعال است.' ("اتصال TUN فعال شد. " + $youtubeStatus) $true $null $proc.Id
} catch {
    if ($proc -and -not $proc.HasExited) { try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {} }
    Remove-Item $PidPath -Force -ErrorAction SilentlyContinue
    Write-ConnectState 'اتصال ناموفق بود.' $_.Exception.Message $true $_.Exception.Message 0
    exit 1
}
