# Rahgozar Windows 1.0 - system-wide TUN proxy manager
# Requires Windows 10/11 x64, Windows PowerShell 5.1, Administrator rights.
$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

# Elevate once because creating a Windows TUN interface and WireGuard service require Administrator rights.
$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object -TypeName System.Security.Principal.WindowsPrincipal -ArgumentList $identity
if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $elevatedArgs = '-NoProfile -ExecutionPolicy Bypass -STA -File "' + $PSCommandPath + '"'
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $elevatedArgs
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Root = Split-Path -Parent $PSCommandPath
$script:DataRoot = Join-Path $env:LOCALAPPDATA 'RahgozarWindows'
$script:EngineDir = Join-Path $script:DataRoot 'engine'
$script:ProfileDir = Join-Path $script:DataRoot 'profiles'
$script:ConfigPath = Join-Path $script:DataRoot 'active-config.json'
$script:LogPath = Join-Path $script:DataRoot 'sing-box.log'
$script:PidPath = Join-Path $script:DataRoot 'sing-box.pid'
$script:CoreProcess = $null
$script:SelectedProxy = $null
$script:SelectedWireGuardName = $null
$script:ScanResults = @()
New-Item -ItemType Directory -Force -Path $script:DataRoot,$script:EngineDir,$script:ProfileDir | Out-Null

function Add-Log([string]$Message) {
    $stamp = (Get-Date).ToString('HH:mm:ss')
    if ($script:LogBox -and -not $script:LogBox.IsDisposed) {
        $script:LogBox.AppendText("[$stamp] $Message`r`n")
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.ScrollToCaret()
    }
}

function Get-SingBoxPath {
    $p = Join-Path $script:EngineDir 'sing-box.exe'
    if (Test-Path $p) { return $p }
    return $null
}

function Install-SingBox {
    $existing = Get-SingBoxPath
    if ($existing) { return $existing }
    $script:StatusLabel.Text = 'در حال دریافت هستهٔ امن sing-box از منبع رسمی...'
    Add-Log 'هستهٔ تونل نصب نشده؛ دریافت نسخهٔ پایدار رسمی آغاز شد.'
    [System.Windows.Forms.Application]::DoEvents()
    $zip = Join-Path $script:DataRoot 'sing-box-windows-amd64.zip'
    $urls = @(
        'https://github.com/SagerNet/sing-box/releases/download/v1.14.7/sing-box-1.14.7-windows-amd64.zip',
        'https://dl.sing-box.org/releases/latest/sing-box-1.14.7-windows-amd64.zip'
    )
    $downloaded = $false
    foreach ($u in $urls) {
        try {
            Add-Log "دریافت از $u"
            Invoke-WebRequest -Uri $u -OutFile $zip -UseBasicParsing -TimeoutSec 180
            if ((Get-Item $zip).Length -gt 5000000) { $downloaded = $true; break }
        } catch {
            Add-Log ('منبع دریافت ناموفق بود: ' + $_.Exception.Message)
        }
    }
    if (-not $downloaded) { throw 'دانلود sing-box انجام نشد. اتصال اینترنت یا دسترسی به GitHub را بررسی کن.' }
    $extract = Join-Path $script:EngineDir 'extract'
    if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
    Expand-Archive -Path $zip -DestinationPath $extract -Force
    $found = Get-ChildItem -Path $extract -Filter 'sing-box.exe' -Recurse | Select-Object -First 1
    if (-not $found) { throw 'فایل sing-box.exe در بستهٔ رسمی پیدا نشد.' }
    Copy-Item $found.FullName (Join-Path $script:EngineDir 'sing-box.exe') -Force
    Get-ChildItem -Path $found.Directory.FullName -File | Where-Object { $_.Name -ne 'sing-box.exe' } | ForEach-Object {
        Copy-Item $_.FullName $script:EngineDir -Force
    }
    Remove-Item $extract -Recurse -Force
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    $engine = Get-SingBoxPath
    $version = & $engine version 2>&1 | Select-Object -First 1
    Add-Log "هسته نصب شد: $version"
    return $engine
}

function Get-ProxyList([string]$Protocol) {
    $url = "https://cdn.jsdelivr.net/gh/ProxyScrape/free-proxy-list@main/proxies/protocols/$Protocol/data.json"
    $data = Invoke-RestMethod -Uri $url -TimeoutSec 25
    return @($data)
}

function Read-ExactBytes([System.IO.Stream]$Stream,[int]$Length) {
    $buffer = New-Object byte[] $Length
    $offset = 0
    while ($offset -lt $Length) {
        $read = $Stream.Read($buffer,$offset,$Length-$offset)
        if ($read -le 0) { throw 'پاسخ SOCKS5 ناقص بود.' }
        $offset += $read
    }
    return ,$buffer
}

function Test-Socks5Udp($Candidate) {
    # Performs SOCKS5 UDP ASSOCIATE and a real DNS/UDP request through the relay.
    $tcp = New-Object System.Net.Sockets.TcpClient
    $udp = $null
    try {
        $async = $tcp.BeginConnect([string]$Candidate.ip,[int]$Candidate.port,$null,$null)
        if (-not $async.AsyncWaitHandle.WaitOne(2500)) { throw 'اتصال TCP به SOCKS5 timeout شد.' }
        $tcp.EndConnect($async)
        $stream = $tcp.GetStream(); $stream.ReadTimeout=2500; $stream.WriteTimeout=2500
        [byte[]]$hello = @(5,1,0)
        $stream.Write($hello,0,$hello.Length)
        $greet = Read-ExactBytes $stream 2
        if ($greet[0] -ne 5 -or $greet[1] -ne 0) { throw 'سرور SOCKS5 بدون احراز هویت را قبول نکرد.' }
        [byte[]]$associate = @(5,3,0,1,0,0,0,0,0,0)
        $stream.Write($associate,0,$associate.Length)
        $head = Read-ExactBytes $stream 4
        if ($head[0] -ne 5 -or $head[1] -ne 0) { throw 'سرور SOCKS5 درخواست UDP ASSOCIATE را قبول نکرد.' }
        $relayAddress = $null
        $portBytes = $null
        switch ([int]$head[3]) {
            1 {
                $tail=Read-ExactBytes $stream 6
                $addrBytes=New-Object byte[] 4; [Array]::Copy($tail,0,$addrBytes,0,4)
                $relayAddress=New-Object System.Net.IPAddress -ArgumentList (,$addrBytes)
                $portBytes=@($tail[4],$tail[5])
            }
            3 {
                $lenBytes=Read-ExactBytes $stream 1; $len=[int]$lenBytes[0]
                $tail=Read-ExactBytes $stream ($len+2)
                $domain=[System.Text.Encoding]::ASCII.GetString($tail,0,$len)
                $resolvedAddresses = [System.Net.Dns]::GetHostAddresses($domain) | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork }
                $relayAddress = $resolvedAddresses | Select-Object -First 1
                $portBytes=@($tail[$len],$tail[$len+1])
            }
            4 { throw 'آدرس رلهٔ IPv6 برای تست فعلی پشتیبانی نمی‌شود.' }
            default { throw 'نوع آدرس رلهٔ SOCKS5 ناشناخته است.' }
        }
        if (-not $relayAddress -or $relayAddress.ToString() -eq '0.0.0.0') { $relayAddress=[System.Net.IPAddress]::Parse([string]$Candidate.ip) }
        $relayPort=([int]$portBytes[0] * 256) + [int]$portBytes[1]
        if ($relayPort -le 0) { throw 'پورت UDP relay نامعتبر است.' }
        $remote=New-Object System.Net.IPEndPoint($relayAddress,$relayPort)
        $udp=New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout=2500
        $id=Get-Random -Minimum 1 -Maximum 65535
        $hi=[byte](($id -shr 8) -band 255); $lo=[byte]($id -band 255)
        $dns=New-Object 'System.Collections.Generic.List[byte]'
        foreach($b in @($hi,$lo,1,0,0,1,0,0,0,0,0,0)) { $dns.Add([byte]$b) }
        foreach($part in 'example.com'.Split('.')) {
            $labelBytes=[System.Text.Encoding]::ASCII.GetBytes($part)
            $dns.Add([byte]$labelBytes.Length)
            foreach($b in $labelBytes) { $dns.Add([byte]$b) }
        }
        foreach($b in @(0,0,1,0,1)) { $dns.Add([byte]$b) }
        $packet=New-Object byte[] (10 + $dns.Count)
        $packet[0]=0; $packet[1]=0; $packet[2]=0; $packet[3]=1
        $packet[4]=1; $packet[5]=1; $packet[6]=1; $packet[7]=1; $packet[8]=0; $packet[9]=53
        $dnsArray = $dns.ToArray(); [Array]::Copy($dnsArray,0,$packet,10,$dnsArray.Length)
        [void]$udp.Send($packet,$packet.Length,$remote)
        $reply=$udp.Receive([ref]$remote)
        if ($reply.Length -lt 22) { throw 'پاسخ DNS از مسیر UDP دریافت نشد.' }
        if ($reply[0] -ne 0 -or $reply[1] -ne 0 -or $reply[2] -ne 0) { throw 'پاسخ UDP پروتکل SOCKS5 معتبر نبود.' }
        if ($reply[10] -ne $hi -or $reply[11] -ne $lo) { throw 'پاسخ DNS با درخواست تطبیق نداشت.' }
        return $true
    } catch {
        return $false
    } finally {
        if ($udp) { $udp.Dispose() }
        if ($tcp) { $tcp.Close() }
    }
}

function Test-ProxySpeed($Candidate) {
    # Measure TCP CONNECT/download independently. SOCKS5 UDP ASSOCIATE is tested later,
    # because many usable SOCKS5 servers support TCP but do not relay UDP.
    $script:LastProxyTestError = $null
    $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if (-not $curl) { throw 'curl.exe پیدا نشد. برای Windows 10/11 به‌روز از نسخهٔ داخلی ویندوز استفاده کن.' }
    $proxyUrl = if ($Candidate.protocol -eq 'socks5') { "socks5h://$($Candidate.ip):$($Candidate.port)" } else { "http://$($Candidate.ip):$($Candidate.port)" }
    $testUrl = 'https://speed.cloudflare.com/__down?bytes=1048576'
    $writeFormat = 'code=%{http_code};speed=%{speed_download};size=%{size_download};connect=%{time_connect}'
    $curlArgs = @('--silent','--show-error','--connect-timeout','4','--max-time','15','--proxy',$proxyUrl,'--output','NUL','--write-out',$writeFormat,$testUrl)
    $stderrPath = [System.IO.Path]::GetTempFileName()
    try {
        $output = & $curl.Source @curlArgs 2> $stderrPath
        $exitCode = $LASTEXITCODE
        # PowerShell 5.1 returns $null for an empty file; never call .Trim() on it.
        $errorText = ''
        if (Test-Path -LiteralPath $stderrPath) {
            try { $stderrContent = [System.IO.File]::ReadAllText($stderrPath) } catch { $stderrContent = '' }
            if ($null -ne $stderrContent) { $errorText = ([string]$stderrContent).Trim() }
        }
        if ($exitCode -ne 0) {
            $script:LastProxyTestError = if ($errorText) { $errorText } else { "curl exit code $exitCode" }
            return $null
        }
        $outputText = ''
        if ($null -ne $output) {
            $outputText = (@($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine)
        }
        $rawResult = ([string]$outputText).Trim()
        $match = [regex]::Match($rawResult,'code=(\d+);speed=([0-9]+(?:\.[0-9]+)?);size=([0-9]+(?:\.[0-9]+)?);connect=([0-9]+(?:\.[0-9]+)?)')
        if (-not $match.Success) {
            $script:LastProxyTestError = 'پاسخ سرعت‌سنج قابل‌خواندن نبود.'
            return $null
        }
        $httpCode = [int]$match.Groups[1].Value
        $bytesPerSecond = [double]::Parse($match.Groups[2].Value,[Globalization.CultureInfo]::InvariantCulture)
        $downloadedBytes = [double]::Parse($match.Groups[3].Value,[Globalization.CultureInfo]::InvariantCulture)
        if ($httpCode -lt 200 -or $httpCode -ge 300) {
            $script:LastProxyTestError = "سرعت‌سنج پاسخ HTTP $httpCode داد."
            return $null
        }
        if ($downloadedBytes -lt 524288 -or $bytesPerSecond -le 0) {
            $script:LastProxyTestError = "دریافت نمونه ناقص بود ($([math]::Round($downloadedBytes)) بایت)."
            return $null
        }
        $mbps = [math]::Round(($bytesPerSecond * 8 / 1000000),2)
        return [pscustomobject]@{
            Protocol=$Candidate.protocol; IP=$Candidate.ip; Port=$Candidate.port
            Country=$Candidate.country_code; Latency=[int]$Candidate.latency_ms
            Mbps=$mbps; Uptime=$Candidate.uptime_percent; HttpCode=$httpCode
            DownloadedBytes=[int64]$downloadedBytes; UdpSupported=$null; GridRow=-1
        }
    } finally {
        Remove-Item $stderrPath -Force -ErrorAction SilentlyContinue
    }
}

$script:ScanProcess = $null
$script:ScanStatusPath = Join-Path $script:DataRoot 'scan-status.json'
$script:ScanLastSequence = 0
$script:ScanTimer = New-Object System.Windows.Forms.Timer
$script:ScanTimer.Interval = 300
$script:ConnectWorkerProcess = $null
$script:ConnectStatusPath = Join-Path $script:DataRoot 'connect-status.json'
$script:ConnectLastSequence = 0
$script:ConnectTimer = New-Object System.Windows.Forms.Timer
$script:ConnectTimer.Interval = 300

function Start-FastestProxyScan([int]$RequestedPort=0) {
    if ($script:ScanProcess -and -not $script:ScanProcess.HasExited) {
        Add-Log 'آزمایش سرورها از قبل در حال اجراست.'
        return
    }
    $country = [string]$script:CountryBox.SelectedItem
    if ($RequestedPort -lt 0 -or $RequestedPort -gt 65535) { throw 'پورت باید بین 1 تا 65535 باشد.' }
    $script:RequestedPort = $RequestedPort
    if (Test-Path $script:ScanStatusPath) { Remove-Item $script:ScanStatusPath -Force -ErrorAction SilentlyContinue }
    $script:ScanLastSequence = 0
    $script:ResultsGrid.Rows.Clear()
    $script:SelectedProxy = $null
    $script:ScanButton.Enabled = $false
    $script:ConnectButton.Enabled = $false
    $script:StatusLabel.Text = 'آزمایش سرورها در پس‌زمینه آغاز شد؛ پنجره پاسخ‌گو می‌ماند.'
    $script:ServerLabel.Text = 'در حال مقایسهٔ سرعت سرورها...'
    Add-Log 'اسکن در فرایند جداگانه اجرا شد تا رابط برنامه قفل نشود.'
    try {
        $workerPath = Join-Path $script:Root 'ProxyScanWorker.ps1'
        if (-not (Test-Path $workerPath)) { throw 'فایل ProxyScanWorker.ps1 پیدا نشد.' }
        $powershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $args = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $workerPath + '" -Country "' + $country.Replace('"','') + '" -Port ' + [string]$RequestedPort + ' -OutputPath "' + $script:ScanStatusPath + '"'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $powershellPath
        $psi.Arguments = $args
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $script:ScanProcess = New-Object System.Diagnostics.Process
        $script:ScanProcess.StartInfo = $psi
        if (-not $script:ScanProcess.Start()) { throw 'فرایند اسکن پس‌زمینه شروع نشد.' }
        $script:ScanTimer.Start()
    } catch {
        $script:ScanButton.Enabled = $true
        $script:ConnectButton.Enabled = $true
        $script:StatusLabel.Text = 'شروع اسکن ناموفق بود.'
        Add-Log ('خطا در شروع اسکن: ' + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'راه‌گذر','OK','Error') | Out-Null
    }
}

function Update-ProxyScanUI {
    if (-not (Test-Path $script:ScanStatusPath)) {
        if ($script:ScanProcess -and $script:ScanProcess.HasExited) {
            $script:ScanTimer.Stop()
            $script:ScanButton.Enabled = $true
            $script:ConnectButton.Enabled = $true
            $script:StatusLabel.Text = 'فرایند اسکن بدون گزارش پایان یافت.'
            Add-Log 'فرایند اسکن پایان یافت، اما فایل وضعیت تولید نشد.'
        }
        return
    }
    try {
        $state = Get-Content -LiteralPath $script:ScanStatusPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch { return }
    if ([int]$state.Sequence -gt $script:ScanLastSequence) {
        $script:ScanLastSequence = [int]$state.Sequence
        if ($state.Status) { $script:StatusLabel.Text = [string]$state.Status }
        if ($state.Log) { Add-Log ([string]$state.Log) }
        $script:ResultsGrid.Rows.Clear()
        foreach ($r in @($state.Results)) {
            if (-not $r -or -not $r.IP) { continue }
            $udpText = if ($null -eq $r.UdpSupported) { 'در انتظار تست' } elseif ($r.UdpSupported) { 'پشتیبانی می‌شود' } else { 'تأیید نشد' }
            $speedText = if ($r.SpeedMeasured -or [double]$r.Mbps -gt 0) { '{0:N2}' -f [double]$r.Mbps } else { 'نامشخص' }
            $ytText = if ($r.YouTubeSupported) { 'دسترسی دارد' } elseif ($null -ne $r.YouTubeSupported) { 'ندارد' } else { 'تست نشده' }
            [void]$script:ResultsGrid.Rows.Add($r.Protocol,$r.IP,$r.Port,$r.Country,$r.Latency,$speedText,$udpText,$ytText)
        }
    }
    if ($state.Done) {
        $script:ScanTimer.Stop()
        $script:ScanButton.Enabled = $true
        $script:ConnectButton.Enabled = $true
        if ($state.Best) {
            $b = $state.Best
            $script:SelectedProxy = [pscustomobject]@{
                type=[string]$b.type; host=[string]$b.host; port=[int]$b.port
                country=[string]$b.country; speed=[double]$b.speed; speed_measured=[bool]$b.speed_measured; udp_supported=[bool]$b.udp_supported; youtube_supported=[bool]$b.youtube_supported
            }
            $udpLabel = if ($script:SelectedProxy.udp_supported) { 'UDP: بله' } else { 'UDP: تأیید نشد' }; $youtubeLabel = if ($script:SelectedProxy.youtube_supported) { 'YouTube: بله' } else { 'YouTube: نامشخص' }
            $speedLabel = if ($script:SelectedProxy.speed_measured) { "$($b.speed) Mbps" } else { 'سرعت نامشخص؛ HTTPS پاسخ داده' }
            $script:ServerLabel.Text = "انتخاب: $($b.host):$($b.port) | $speedLabel | $($b.country) | $udpLabel | $youtubeLabel"
            $script:StatusLabel.Text = if ($script:SelectedProxy.speed_measured) { "سرور با سرعت دانلود $($b.speed) Mbps انتخاب شد." } else { 'پروکسی اتصال HTTPS را برقرار کرد، اما مقصدهای سنجش سرعت در دسترس نبودند؛ سرعت نامشخص است.' }
            Add-Log 'اسکن تمام شد؛ فقط پروکسی که دسترسی مستقیم HTTPS به YouTube داشت انتخاب شد.'
        } else {
            $message = if ($state.Error) { [string]$state.Error } else { 'هیچ سرور مناسبی پیدا نشد.' }
            if ([string]$state.Status -eq 'No YouTube-capable proxy found.') {
                $script:StatusLabel.Text = 'هیچ‌یک از پروکسی‌های آزمایش‌شده به YouTube دسترسی نداشتند.'
            } else {
                $script:StatusLabel.Text = 'تست سرورها کامل نشد.'
            }
            Add-Log ('نتیجهٔ اسکن: ' + $message)
            [System.Windows.Forms.MessageBox]::Show($message,'راه‌گذر','OK','Warning') | Out-Null
        }
        if ($script:ScanProcess) { $script:ScanProcess.Refresh(); $script:ScanProcess.Dispose(); $script:ScanProcess = $null }
    }
}
$script:ScanTimer.Add_Tick({ Update-ProxyScanUI })

function Build-SingBoxConfig($Proxy) {
    $out = if ($Proxy.type -eq 'socks5') {
        @{ type='socks'; tag='proxy'; server=$Proxy.host; server_port=[int]$Proxy.port; version='5' }
    } else {
        @{ type='http'; tag='proxy'; server=$Proxy.host; server_port=[int]$Proxy.port }
    }
    if ($script:UsernameBox.Text.Trim()) { $out.username = $script:UsernameBox.Text.Trim() }
    if ($script:PasswordBox.Text) { $out.password = $script:PasswordBox.Text }
    $config = @{
        log = @{ level='info'; timestamp=$true }
        dns = @{
            servers = @(@{ type='https'; tag='dns-remote'; server='1.1.1.1'; tls=@{ enabled=$true; server_name='cloudflare-dns.com' }; detour='proxy' })
            final = 'dns-remote'
            # Public SOCKS5 relays are commonly IPv4-only; avoid AAAA-first/IPv6 stalls.
            strategy = 'ipv4_only'
        }
        inbounds = @(@{
            type='tun'; tag='tun-in'; interface_name='Rahgozar-TUN';
            address=@('172.19.0.1/30','fdfe:dcba:9876::1/126');
            mtu=1280; auto_route=$true; strict_route=$true; stack='mixed'; dns_mode='hijack'
            route_exclude_address=@('10.0.0.0/8','127.0.0.0/8','169.254.0.0/16','172.16.0.0/12','192.168.0.0/16','::1/128','fc00::/7','fe80::/10')
        })
        outbounds = @($out,@{ type='direct'; tag='direct' })
        route = @{
            auto_detect_interface=$true
            final='proxy'
            rules=@()
        }
    }
    # Many public SOCKS5 servers relay TCP but do not relay UDP/443 (QUIC).
    # Reject QUIC explicitly so browsers retry HTTPS over TCP instead of hanging/resetting.
    if ($script:QuicFallbackCheck -and $script:QuicFallbackCheck.Checked) {
        $config.route.rules = @(@{ network=@('udp'); port=@(443); action='reject' })
    }
    # sing-box expects JSON bytes without a UTF-8 BOM. Windows PowerShell 5.1's
    # Set-Content -Encoding UTF8 writes a BOM, so write the file explicitly.
    $jsonText = $config | ConvertTo-Json -Depth 20
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:ConfigPath, $jsonText, $utf8NoBom)
}

function Connect-SystemProxy {
    if ($script:SelectedWireGuardName) { [System.Windows.Forms.MessageBox]::Show('ابتدا اتصال WireGuard را قطع کن.','راه‌گذر') | Out-Null; return }
    if ($script:ConnectWorkerProcess -and -not $script:ConnectWorkerProcess.HasExited) {
        Add-Log 'فرایند اتصال از قبل در حال اجراست.'
        return
    }
    $proxy = $script:SelectedProxy
    if (-not $proxy) {
        $manualIP = ([string]$script:IPBox.Text).Trim()
        $portText = ([string]$script:PortBox.Text).Trim()
        $parsedIP = $null
        $manualPort = 0
        if (-not [System.Net.IPAddress]::TryParse($manualIP,[ref]$parsedIP)) {
            [System.Windows.Forms.MessageBox]::Show('یک آدرس IP معتبر وارد کن.','IP نامعتبر','OK','Warning') | Out-Null
            return
        }
        if (-not [int]::TryParse($portText,[ref]$manualPort) -or $manualPort -lt 1 -or $manualPort -gt 65535) {
            [System.Windows.Forms.MessageBox]::Show('پورت باید عددی بین 1 تا 65535 باشد.','پورت نامعتبر','OK','Warning') | Out-Null
            return
        }
        Add-Log ('آزمایش پروکسی دستی ' + $manualIP + ':' + $manualPort + ' آغاز شد.')
        $candidate = [pscustomobject]@{ protocol='socks5'; ip=$manualIP; port=$manualPort; country_code='Manual'; latency_ms=0; uptime_percent=100 }
        try { $tested = Test-ProxySpeed $candidate } catch { $tested = $null; $script:LastProxyTestError = $_.Exception.Message }
        if (-not $tested) {
            $detail = if ($script:LastProxyTestError) { [string]$script:LastProxyTestError } else { 'اتصال SOCKS5 و HTTPS تأیید نشد.' }
            Add-Log ('آزمایش ' + $manualIP + ':' + $manualPort + ' ناموفق بود: ' + $detail)
            [System.Windows.Forms.MessageBox]::Show(('این IP و پورت قابل استفاده تأیید نشد.' + [Environment]::NewLine + $detail),'آزمایش ناموفق','OK','Warning') | Out-Null
            return
        }
        $script:SelectedProxy = [pscustomobject]@{
            type='socks5'; host=$manualIP; port=$manualPort; country='Manual'
            speed=[double]$tested.Mbps; speed_measured=([double]$tested.Mbps -gt 0)
            udp_supported=$false; youtube_supported=$null
        }
        $proxy = $script:SelectedProxy
        Add-Log ('پروکسی دستی ' + $manualIP + ':' + $manualPort + ' آزمون HTTPS را پاس کرد؛ آماده‌سازی TUN آغاز می‌شود.')
    }
    if ($proxy.type -eq 'http') {
        $warning = [System.Windows.Forms.MessageBox]::Show('پروکسی HTTP CONNECT فقط TCP را عبور می‌دهد؛ UDP برنامه‌ها و بازی‌ها ممکن است کار نکنند. برای UDP از SOCKS5 دارای UDP یا WireGuard استفاده کن. ادامه می‌دهی؟','محدودیت HTTP','YesNo','Warning')
        if ($warning -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    if ($proxy.type -eq 'socks5' -and $proxy.PSObject.Properties.Name -contains 'udp_supported' -and -not $proxy.udp_supported) {
        $warning = [System.Windows.Forms.MessageBox]::Show('این SOCKS5 دانلود TCP را انجام داده، اما آزمون UDP آن پاسخ نداده است. وب‌سایت‌ها و برنامه‌های TCP ممکن است کار کنند؛ بازی‌ها، تماس‌ها و برنامه‌های UDP ممکن است کار نکنند. برای پوشش کامل‌تر UDP از WireGuard Full Tunnel استفاده کن. با این محدودیت وصل شوی؟','محدودیت UDP','YesNo','Warning')
        if ($warning -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    if ($script:CoreProcess -and -not $script:CoreProcess.HasExited) { [System.Windows.Forms.MessageBox]::Show('تونل قبلاً فعال است.','راه‌گذر') | Out-Null; return }
    try {
        if ($script:QuicFallbackCheck -and $script:QuicFallbackCheck.Checked) {
            Add-Log 'حالت سازگاری روشن است: UDP/443 (QUIC) رد می‌شود تا سایت‌ها از HTTPS/TCP استفاده کنند.'
        } else {
            Add-Log 'حالت QUIC روشن است؛ UDP/443 از تونل عبور می‌کند و به پشتیبانی UDP سرور وابسته است.'
        }
        Add-Log 'MTU تونل روی 1280 تنظیم شد تا خطر قطعه‌قطعه‌شدن بسته‌ها در مسیرهای محدود کمتر شود.'
        Build-SingBoxConfig $proxy
        if (Test-Path $script:ConnectStatusPath) { Remove-Item $script:ConnectStatusPath -Force -ErrorAction SilentlyContinue }
        $script:ConnectLastSequence = 0
        $script:StatusLabel.Text = 'در حال آماده‌سازی اتصال در پس‌زمینه؛ پنجره پاسخ‌گو می‌ماند.'
        $script:ConnectButton.Enabled = $false
        $script:DisconnectButton.Enabled = $false
        Add-Log 'راه‌اندازی تونل به فرایند پس‌زمینه منتقل شد.'
        $workerPath = Join-Path $script:Root 'ConnectionWorker.ps1'
        if (-not (Test-Path $workerPath)) { throw 'فایل ConnectionWorker.ps1 پیدا نشد.' }
        $powershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $args = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $workerPath + '" -EngineDir "' + $script:EngineDir + '" -ConfigPath "' + $script:ConfigPath + '" -DataRoot "' + $script:DataRoot + '" -StatusPath "' + $script:ConnectStatusPath + '" -LogPath "' + $script:LogPath + '" -ErrorLogPath "' + (Join-Path $script:DataRoot 'sing-box-error.log') + '" -PidPath "' + $script:PidPath + '"'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $powershellPath
        $psi.Arguments = $args
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $script:ConnectWorkerProcess = New-Object System.Diagnostics.Process
        $script:ConnectWorkerProcess.StartInfo = $psi
        if (-not $script:ConnectWorkerProcess.Start()) { throw 'فرایند اتصال پس‌زمینه شروع نشد.' }
        $script:ConnectTimer.Start()
    } catch {
        $script:ConnectButton.Enabled = $true
        $script:DisconnectButton.Enabled = $false
        $script:StatusLabel.Text = 'شروع اتصال ناموفق بود.'
        Add-Log ('خطای شروع اتصال: ' + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'راه‌گذر','OK','Error') | Out-Null
    }
}

function Update-ConnectUI {
    if (-not (Test-Path $script:ConnectStatusPath)) {
        if ($script:ConnectWorkerProcess -and $script:ConnectWorkerProcess.HasExited) {
            $script:ConnectTimer.Stop()
            $script:ConnectButton.Enabled = $true
            $script:DisconnectButton.Enabled = $false
            $script:StatusLabel.Text = 'فرایند اتصال بدون گزارش پایان یافت.'
            Add-Log 'فرایند اتصال پایان یافت، اما فایل وضعیت ایجاد نشد.'
        }
        return
    }
    try { $state = Get-Content -LiteralPath $script:ConnectStatusPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return }
    if ([int]$state.Sequence -gt $script:ConnectLastSequence) {
        $script:ConnectLastSequence = [int]$state.Sequence
        if ($state.Status) { $script:StatusLabel.Text = [string]$state.Status }
        if ($state.Log) { Add-Log ([string]$state.Log) }
    }
    if ($state.Done) {
        $script:ConnectTimer.Stop()
        if ([int]$state.Pid -gt 0) {
            try {
                $script:CoreProcess = [System.Diagnostics.Process]::GetProcessById([int]$state.Pid)
                $script:CoreProcess.Refresh()
                if ($script:CoreProcess.HasExited) { throw 'فرایند تونل بلافاصله پس از شروع متوقف شد.' }
                $script:StatusLabel.Text = 'تونل سراسری فعال است.'
                if ($script:SelectedProxy) { $script:ServerLabel.Text = "سرور فعال: $($script:SelectedProxy.host):$($script:SelectedProxy.port) | $($script:SelectedProxy.type)" }
                $script:ConnectButton.Enabled = $false
                $script:DisconnectButton.Enabled = $true
                Add-Log 'تونل TUN فعال شد؛ اسکن و اتصال در پس‌زمینه انجام شدند و رابط قفل نشد.'
            } catch {
                $script:CoreProcess = $null
                $script:ConnectButton.Enabled = $true
                $script:DisconnectButton.Enabled = $false
                $script:StatusLabel.Text = 'اتصال برقرار نشد.'
                Add-Log ('خطای بررسی فرایند تونل: ' + $_.Exception.Message)
            }
        } else {
            $script:ConnectButton.Enabled = $true
            $script:DisconnectButton.Enabled = $false
            $script:StatusLabel.Text = 'اتصال ناموفق بود.'
            $message = if ($state.Error) { [string]$state.Error } else { 'اتصال کامل نشد.' }
            Add-Log ('خطای اتصال: ' + $message)
            [System.Windows.Forms.MessageBox]::Show($message,'راه‌گذر','OK','Error') | Out-Null
        }
        if ($script:ConnectWorkerProcess) { $script:ConnectWorkerProcess.Refresh(); $script:ConnectWorkerProcess.Dispose(); $script:ConnectWorkerProcess = $null }
    }
}
$script:ConnectTimer.Add_Tick({ Update-ConnectUI })

function Disconnect-SystemProxy {
    try {
        if ($script:CoreProcess -and -not $script:CoreProcess.HasExited) {
            Stop-Process -Id $script:CoreProcess.Id -Force -ErrorAction SilentlyContinue
            $script:CoreProcess = $null
        } elseif (Test-Path $script:PidPath) {
            $pidValue = [int](Get-Content $script:PidPath -Raw)
            Stop-Process -Id $pidValue -Force -ErrorAction SilentlyContinue
        }
        Remove-Item $script:PidPath -Force -ErrorAction SilentlyContinue
        $script:StatusLabel.Text = 'اتصال قطع شد.'
        $script:ConnectButton.Enabled = $true
        $script:DisconnectButton.Enabled = $false
        Add-Log 'فرایند sing-box متوقف شد؛ رابط TUN باید توسط هسته جمع‌آوری شود.'
    } catch { Add-Log ('خطای قطع اتصال: ' + $_.Exception.Message) }
}

function Find-WireGuardExe {
    $paths = @("$env:ProgramFiles\WireGuard\wireguard.exe", "${env:ProgramFiles(x86)}\WireGuard\wireguard.exe")
    foreach ($p in $paths) { if (Test-Path $p) { return $p } }
    return $null
}

function Import-WireGuardProfile {
    $wg = Find-WireGuardExe
    if (-not $wg) {
        $choice = [System.Windows.Forms.MessageBox]::Show('برنامهٔ رسمی WireGuard for Windows نصب نیست. صفحهٔ دانلود رسمی باز شود؟','WireGuard','YesNo','Question')
        if ($choice -eq 'Yes') { Start-Process 'https://www.wireguard.com/install/' }
        return
    }
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Filter = 'WireGuard config (*.conf)|*.conf'
    $dialog.Title = 'انتخاب فایل VPN با پسوند conf'
    if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $text = Get-Content $dialog.FileName -Raw
    if ($text -notmatch '(?im)^\s*AllowedIPs\s*=.*0\.0\.0\.0/0') {
        [System.Windows.Forms.MessageBox]::Show('این فایل مسیر 0.0.0.0/0 ندارد؛ بنابراین همهٔ ترافیک IPv4 ویندوز از تونل عبور نمی‌کند. فایل Full Tunnel انتخاب کن.','راه‌گذر','OK','Warning') | Out-Null
        return
    }
    if ($text -notmatch '(?im)^\s*AllowedIPs\s*=.*::/0') {
        $confirm = [System.Windows.Forms.MessageBox]::Show('این فایل ::/0 ندارد؛ ترافیک IPv6 ممکن است خارج از تونل بماند. با همین فایل ادامه می‌دهی؟','هشدار IPv6','YesNo','Warning')
        if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    Disconnect-SystemProxy
    $name = [System.IO.Path]::GetFileNameWithoutExtension($dialog.FileName) -replace '[^a-zA-Z0-9_-]','_'
    $dest = Join-Path $script:ProfileDir ($name + '.conf')
    Copy-Item $dialog.FileName $dest -Force
    $p = Start-Process -FilePath $wg -ArgumentList "/installtunnelservice `"$dest`"" -PassThru -Wait -WindowStyle Hidden
    if ($p.ExitCode -ne 0) { throw 'نصب سرویس WireGuard ناموفق بود. فایل پیکربندی و دسترسی مدیر را بررسی کن.' }
    $script:SelectedWireGuardName = $name
    $script:StatusLabel.Text = "WireGuard فعال شد: $name"
    $script:ConnectButton.Enabled = $false
    $script:DisconnectButton.Enabled = $true
    Add-Log "تونل WireGuard برای همهٔ برنامه‌های ویندوز نصب و فعال شد: $name"
}

function Disconnect-WireGuardProfile {
    if (-not $script:SelectedWireGuardName) { return $false }
    $wg = Find-WireGuardExe
    if ($wg) {
        Start-Process -FilePath $wg -ArgumentList "/uninstalltunnelservice $($script:SelectedWireGuardName)" -Wait -WindowStyle Hidden | Out-Null
        Add-Log 'سرویس WireGuard قطع شد.'
    }
    $script:SelectedWireGuardName = $null
    $script:StatusLabel.Text = 'WireGuard قطع شد.'
    $script:ConnectButton.Enabled = $true
    $script:DisconnectButton.Enabled = $false
    return $true
}

# ---------------- UI ----------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'راه‌گذر ویندوز | Rahgozar Windows 1.0.9'
$form.Size = New-Object System.Drawing.Size(900,760)
$form.MinimumSize = New-Object System.Drawing.Size(860,700)
$form.StartPosition = 'CenterScreen'
$form.KeyPreview = $true
$form.RightToLeft = 'Yes'
$form.RightToLeftLayout = $true
$form.Font = New-Object System.Drawing.Font('Segoe UI',9)
$form.BackColor = [System.Drawing.Color]::FromArgb(246,245,251)

$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'; $header.Height = 78; $header.BackColor = [System.Drawing.Color]::FromArgb(91,43,165)
$title = New-Object System.Windows.Forms.Label
$title.Text = 'راه‌گذر ویندوز'; $title.ForeColor = [System.Drawing.Color]::White; $title.Font = New-Object System.Drawing.Font('Segoe UI',19,[System.Drawing.FontStyle]::Bold); $title.AutoSize = $true; $title.Location = New-Object System.Drawing.Point(650,12)
$header.Controls.Add($title)
$sub = New-Object System.Windows.Forms.Label
$sub.Text = 'تونل سراسری برای برنامه‌های ویندوز | انتخاب سرور بر اساس سرعت دانلود'; $sub.ForeColor = [System.Drawing.Color]::White; $sub.AutoSize = $true; $sub.Location = New-Object System.Drawing.Point(360,48)
$header.Controls.Add($sub)

$main = New-Object System.Windows.Forms.Panel
$main.Dock = 'Fill'; $main.AutoScroll = $true; $main.TabStop = $true; $main.Padding = New-Object System.Windows.Forms.Padding -ArgumentList 14
# Reserve enough scrollable height even when WinForms does not calculate child extents consistently.
$main.AutoScrollMinSize = New-Object System.Drawing.Size(0,740)
$form.Controls.Add($main)
$form.Controls.Add($header)
# Docking runs from back to front: reserve the header first, then fill the remaining area with the scroll panel.
$form.Controls.SetChildIndex($main,0)
$form.Controls.SetChildIndex($header,1)

$group = New-Object System.Windows.Forms.GroupBox
$group.Text = 'ورود دستی IP و پورت یا انتخاب خودکار سرور'; $group.Location = New-Object System.Drawing.Point(14,12); $group.Size = New-Object System.Drawing.Size(830,185); $main.Controls.Add($group)

function New-Label($text,$x,$y,$w=120) { $l=New-Object System.Windows.Forms.Label; $l.Text=$text; $l.Location=New-Object System.Drawing.Point($x,$y); $l.Size=New-Object System.Drawing.Size($w,24); return $l }
function New-Button($text,$x,$y,$w,$color) { $b=New-Object System.Windows.Forms.Button; $b.Text=$text; $b.Location=New-Object System.Drawing.Point($x,$y); $b.Size=New-Object System.Drawing.Size($w,34); $b.FlatStyle='Flat'; $b.BackColor=$color; $b.ForeColor=[System.Drawing.Color]::White; $b.FlatAppearance.BorderSize=0; return $b }

$group.Controls.Add((New-Label 'کشور سرور' 670 28 95))
$script:CountryBox = New-Object System.Windows.Forms.ComboBox
$script:CountryBox.Location=New-Object System.Drawing.Point(520,25); $script:CountryBox.Size=New-Object System.Drawing.Size(140,25); $script:CountryBox.DropDownStyle='DropDownList'
@('همه کشورها','DE','NL','US','GB','FR','CA','TR','PL','RO','SE','CH') | ForEach-Object { [void]$script:CountryBox.Items.Add($_) }; $script:CountryBox.SelectedIndex=0
$group.Controls.Add($script:CountryBox)
$group.Controls.Add((New-Label 'پروتکل' 395 28 110))
$script:ProtocolBox=New-Object System.Windows.Forms.ComboBox; $script:ProtocolBox.Location=New-Object System.Drawing.Point(285,25); $script:ProtocolBox.Size=New-Object System.Drawing.Size(100,25); $script:ProtocolBox.DropDownStyle='DropDownList'; [void]$script:ProtocolBox.Items.Add('socks5'); $script:ProtocolBox.SelectedIndex=0; $script:ProtocolBox.Enabled=$false; $group.Controls.Add($script:ProtocolBox)
$group.Controls.Add((New-Label 'IP سرور' 670 68 145))
$script:IPBox=New-Object System.Windows.Forms.TextBox; $script:IPBox.Location=New-Object System.Drawing.Point(470,65); $script:IPBox.Size=New-Object System.Drawing.Size(190,25); $script:IPBox.MaxLength=45; $group.Controls.Add($script:IPBox)
$group.Controls.Add((New-Label 'پورت سرور' 670 106 95))
$script:PortBox=New-Object System.Windows.Forms.TextBox; $script:PortBox.Location=New-Object System.Drawing.Point(470,103); $script:PortBox.Size=New-Object System.Drawing.Size(190,25); $script:PortBox.MaxLength=5; $group.Controls.Add($script:PortBox)
$script:UsernameBox=New-Object System.Windows.Forms.TextBox
$script:PasswordBox=New-Object System.Windows.Forms.TextBox
$script:ScanButton=New-Button 'جستجوی خودکار سرور' 20 25 245 ([System.Drawing.Color]::FromArgb(91,43,165)); $group.Controls.Add($script:ScanButton)
$group.Controls.Add((New-Label 'سرعت TCP جداگانه سنجیده می‌شود؛ UDP فقط برای سرورهای برتر آزمایش می‌شود.' 20 72 245))
$script:QuicFallbackCheck = New-Object System.Windows.Forms.CheckBox
$script:QuicFallbackCheck.Text = 'سازگاری سایت‌ها: غیرفعال‌کردن QUIC (UDP 443)'
$script:QuicFallbackCheck.Location = New-Object System.Drawing.Point(20,140)
$script:QuicFallbackCheck.Size = New-Object System.Drawing.Size(360,24)
$script:QuicFallbackCheck.Checked = $true
$script:QuicFallbackCheck.AutoSize = $false
$script:QuicFallbackCheck.ForeColor = [System.Drawing.Color]::FromArgb(65,55,85)
$group.Controls.Add($script:QuicFallbackCheck)
$script:QuicToolTip = New-Object System.Windows.Forms.ToolTip
$script:QuicToolTip.SetToolTip($script:QuicFallbackCheck,'بسیاری از پروکسی‌های عمومی SOCKS5 فقط TCP را عبور می‌دهند. با ردکردن UDP پورت ۴۴۳، مرورگر به HTTPS روی TCP برمی‌گردد. برای برنامه‌هایی که QUIC لازم دارند، تیک را بردار.')

$gridGroup=New-Object System.Windows.Forms.GroupBox; $gridGroup.Text='نتایج سرعت واقعی'; $gridGroup.Location=New-Object System.Drawing.Point(14,207); $gridGroup.Size=New-Object System.Drawing.Size(830,160); $main.Controls.Add($gridGroup)
$script:ResultsGrid=New-Object System.Windows.Forms.DataGridView
$script:ResultsGrid.Location=New-Object System.Drawing.Point(12,24); $script:ResultsGrid.Size=New-Object System.Drawing.Size(800,122); $script:ResultsGrid.ReadOnly=$true; $script:ResultsGrid.AllowUserToAddRows=$false; $script:ResultsGrid.RowHeadersVisible=$false; $script:ResultsGrid.AutoSizeColumnsMode='Fill'; $script:ResultsGrid.SelectionMode='FullRowSelect'; $script:ResultsGrid.BackgroundColor=[System.Drawing.Color]::White
foreach($col in @('نوع','IP','پورت','کشور','پینگ ms','دانلود Mbps','وضعیت UDP','دسترسی YouTube')) { [void]$script:ResultsGrid.Columns.Add($col,$col) }
$gridGroup.Controls.Add($script:ResultsGrid)

$actions=New-Object System.Windows.Forms.GroupBox; $actions.Text='اتصال سراسری'; $actions.Location=New-Object System.Drawing.Point(14,377); $actions.Size=New-Object System.Drawing.Size(830,105); $main.Controls.Add($actions)
$script:ConnectButton=New-Button 'اتصال همهٔ برنامه‌های ویندوز' 570 30 240 ([System.Drawing.Color]::FromArgb(25,142,91)); $script:ConnectButton.Enabled=$true; $actions.Controls.Add($script:ConnectButton)
$script:DisconnectButton=New-Button 'قطع اتصال' 390 30 160 ([System.Drawing.Color]::FromArgb(185,55,68)); $script:DisconnectButton.Enabled=$false; $actions.Controls.Add($script:DisconnectButton)
$script:WireGuardButton=New-Button 'واردکردن VPN WireGuard' 205 30 170 ([System.Drawing.Color]::FromArgb(65,105,170)); $actions.Controls.Add($script:WireGuardButton)
$script:OpenDataButton=New-Button 'پوشهٔ تنظیمات' 20 30 165 ([System.Drawing.Color]::FromArgb(100,100,115)); $actions.Controls.Add($script:OpenDataButton)

$script:StatusLabel=New-Object System.Windows.Forms.Label; $script:StatusLabel.Location=New-Object System.Drawing.Point(30,492); $script:StatusLabel.Size=New-Object System.Drawing.Size(800,27); $script:StatusLabel.Font=New-Object System.Drawing.Font('Segoe UI',10,[System.Drawing.FontStyle]::Bold); $script:StatusLabel.Text='آماده — IP و پورت را وارد کن و اتصال را بزن.'; $main.Controls.Add($script:StatusLabel)
$script:ServerLabel=New-Object System.Windows.Forms.Label; $script:ServerLabel.Location=New-Object System.Drawing.Point(30,522); $script:ServerLabel.Size=New-Object System.Drawing.Size(800,25); $script:ServerLabel.Text='سرور انتخاب نشده است.'; $main.Controls.Add($script:ServerLabel)
$script:LogBox=New-Object System.Windows.Forms.TextBox; $script:LogBox.Location=New-Object System.Drawing.Point(25,555); $script:LogBox.Size=New-Object System.Drawing.Size(810,105); $script:LogBox.Name='RahgozarLogBox'; $script:LogBox.Multiline=$true; $script:LogBox.ReadOnly=$true; $script:LogBox.ScrollBars='Vertical'; $script:LogBox.Font=New-Object System.Drawing.Font('Consolas',8); $main.Controls.Add($script:LogBox)
$note=New-Object System.Windows.Forms.Label; $note.Location=New-Object System.Drawing.Point(22,668); $note.Size=New-Object System.Drawing.Size(815,44); $note.Text='نکته: سرعت دانلود TCP مستقل از UDP سنجیده می‌شود. سرور ممکن است TCP داشته باشد ولی UDP نداشته باشد؛ در این حالت وب کار می‌کند اما بعضی بازی‌ها/تماس‌ها ممکن است نه. برای تونل سراسری با UDP از WireGuard Full Tunnel استفاده کن. سرور عمومی رایگان امن یا پایدار تضمین‌شده نیست.'; $note.ForeColor=[System.Drawing.Color]::FromArgb(105,65,35); $main.Controls.Add($note)

# Route mouse-wheel messages to the scrollable main panel even when a button/label has focus.
# The log and results grid retain their own native scrolling behavior.
$wheelFilterSource = @'
using System;
using System.Drawing;
using System.Windows.Forms;

public sealed class RahgozarWheelMessageFilter : IMessageFilter
{
    private readonly Panel host;
    private readonly Control logBox;
    private readonly Control resultsGrid;
    private int wheelRemainder;

    public RahgozarWheelMessageFilter(Panel scrollHost, Control log, Control grid)
    {
        host = scrollHost;
        logBox = log;
        resultsGrid = grid;
        wheelRemainder = 0;
    }

    public bool PreFilterMessage(ref Message m)
    {
        if (m.Msg != 0x020A || host == null || host.IsDisposed || !host.IsHandleCreated || !host.Visible)
            return false;

        Point cursor = Control.MousePosition;
        if (!host.RectangleToScreen(host.ClientRectangle).Contains(cursor))
            return false;

        Control target = host;
        while (target != null)
        {
            Point local = target.PointToClient(cursor);
            Control child = target.GetChildAtPoint(local, GetChildAtPointSkip.Invisible);
            if (child == null) break;
            target = child;
        }

        // Let the log and results grid consume their own wheel input.
        if (target == logBox || target == resultsGrid)
            return false;

        int delta = unchecked((short)((m.WParam.ToInt64() >> 16) & 0xffff));
        if (delta == 0) return false;
        wheelRemainder += delta;
        int notches = wheelRemainder / 120;
        wheelRemainder -= notches * 120;
        if (notches == 0) return true;

        int lines = SystemInformation.MouseWheelScrollLines;
        if (lines == 0) return true;
        int step = lines < 0 ? Math.Max(120, host.ClientSize.Height - 40) : Math.Max(60, lines * 24);
        int current = Math.Max(0, -host.AutoScrollPosition.Y);
        int max = Math.Max(0, host.VerticalScroll.Maximum - host.VerticalScroll.LargeChange + 1);
        int next = Math.Max(0, Math.Min(max, current - (notches * step)));
        host.AutoScrollPosition = new Point(0, next);
        return true;
    }
}
'@
$formsAssemblyPath = [System.Windows.Forms.Form].Assembly.Location
$drawingAssemblyPath = [System.Drawing.Point].Assembly.Location
Add-Type -TypeDefinition $wheelFilterSource -ReferencedAssemblies @($formsAssemblyPath,$drawingAssemblyPath)
$script:WheelFilter = [RahgozarWheelMessageFilter]::new($main,$script:LogBox,$script:ResultsGrid)
[System.Windows.Forms.Application]::AddMessageFilter($script:WheelFilter)

$script:IPBox.Add_TextChanged({ $script:SelectedProxy = $null })
$script:PortBox.Add_TextChanged({ $script:SelectedProxy = $null })
$script:ScanButton.Add_Click({ Start-FastestProxyScan })
$script:ConnectButton.Add_Click({ Connect-SystemProxy })
$script:DisconnectButton.Add_Click({ if (-not (Disconnect-WireGuardProfile)) { Disconnect-SystemProxy }; $script:DisconnectButton.Enabled=$false })
$script:WireGuardButton.Add_Click({ try { Import-WireGuardProfile } catch { Add-Log $_.Exception.Message; [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'WireGuard') | Out-Null } })
$script:OpenDataButton.Add_Click({ Start-Process explorer.exe $script:DataRoot })
$form.Add_FormClosing({ if ($script:ScanTimer) { $script:ScanTimer.Stop(); $script:ScanTimer.Dispose() }; if ($script:ConnectTimer) { $script:ConnectTimer.Stop(); $script:ConnectTimer.Dispose() }; if ($script:ScanProcess -and -not $script:ScanProcess.HasExited) { try { $script:ScanProcess.Kill() } catch {} }; if ($script:ConnectWorkerProcess -and -not $script:ConnectWorkerProcess.HasExited) { try { $script:ConnectWorkerProcess.Kill() } catch {} }; if ($script:WheelFilter) { [System.Windows.Forms.Application]::RemoveMessageFilter($script:WheelFilter) }; if ($script:SelectedWireGuardName) { [void](Disconnect-WireGuardProfile) }; if (($script:CoreProcess -and -not $script:CoreProcess.HasExited) -or (Test-Path $script:PidPath)) { Disconnect-SystemProxy } })

Add-Log 'راه‌گذر ویندوز اجرا شد.'
Add-Log 'برای اتصال سراسری، TUN از sing-box استفاده می‌کند و نیازمند دسترسی مدیر است.'
$form.Add_KeyDown({
    param($sender,$e)
    if ($sender.ActiveControl -is [System.Windows.Forms.TextBoxBase] -or $sender.ActiveControl -is [System.Windows.Forms.ComboBox]) { return }
    $current = [math]::Max(0,-$main.AutoScrollPosition.Y)
    $max = [math]::Max(0,$main.VerticalScroll.Maximum - $main.VerticalScroll.LargeChange + 1)
    $target = $current
    switch ($e.KeyCode) {
        'PageDown' { $target = [math]::Min($max,$current + [math]::Max(120,$main.ClientSize.Height - 60)); $e.Handled = $true }
        'PageUp'   { $target = [math]::Max(0,$current - [math]::Max(120,$main.ClientSize.Height - 60)); $e.Handled = $true }
        'Home'     { $target = 0; $e.Handled = $true }
        'End'      { $target = $max; $e.Handled = $true }
    }
    if ($e.Handled) { $main.AutoScrollPosition = New-Object System.Drawing.Point(0,[int]$target) }
})

$form.Add_Shown({ $form.Activate() })
[void]$form.ShowDialog()
