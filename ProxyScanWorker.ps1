param(
    [Parameter(Mandatory=$true)][string]$Country,
    [int]$Port=0,
    [Parameter(Mandatory=$true)][string]$OutputPath
)
$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$script:Sequence = 0
$script:LastError = $null
$script:TlsCertificateErrorCount = 0
$script:YouTubeTlsCertificateErrorCount = 0

function Write-ScanState([string]$Status, [string]$Log, [object[]]$Results, [bool]$Done=$false, [string]$ErrorMessage=$null, $Best=$null) {
    $script:Sequence++
    $payload = [ordered]@{
        Sequence = $script:Sequence
        Status = $Status
        Log = $Log
        Results = @($Results)
        Done = $Done
        Error = $ErrorMessage
        Best = $Best
    }
    $tempPath = $OutputPath + '.tmp'
    $json = $payload | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($tempPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tempPath -Destination $OutputPath -Force
}

function Get-ProxyList([string]$Protocol) {
    # HProxy provides a live, pre-verified pool with latency and uptime metadata.
    # Keep ProxyScrape as a secondary source so a temporary provider outage does
    # not prevent scanning. Every candidate is still tested locally below.
    $combined = New-Object System.Collections.ArrayList
    $seen = @{}
    $normalizedProtocol = $Protocol.ToLowerInvariant()

    try {
        $uri = "https://hproxy.com/api/proxy-list?format=json&protocol=$normalizedProtocol"
        $hproxyResponse = Invoke-RestMethod -Uri $uri -TimeoutSec 25
        # The documented API returns a JSON array. Also accept common wrapper shapes
        # so a harmless response-format change does not silently produce zero rows.
        if ($hproxyResponse -is [System.Array]) { $hproxyRows = @($hproxyResponse) }
        elseif ($null -ne $hproxyResponse.data) { $hproxyRows = @($hproxyResponse.data) }
        elseif ($null -ne $hproxyResponse.proxies) { $hproxyRows = @($hproxyResponse.proxies) }
        else { $hproxyRows = @($hproxyResponse) }
        foreach ($row in $hproxyRows) {
            $ip = [string]$row.ip
            $portValue = 0
            if (-not [int]::TryParse([string]$row.port, [ref]$portValue)) { continue }
            if ([string]::IsNullOrWhiteSpace($ip) -or $portValue -lt 1 -or $portValue -gt 65535) { continue }
            $protocolValues = @($row.protocols | ForEach-Object { [string]$_ })
            if ($protocolValues.Count -gt 0 -and (($protocolValues -join ',').ToLowerInvariant() -notmatch [regex]::Escape($normalizedProtocol))) { continue }
            $key = $ip + ':' + $portValue
            if ($seen.ContainsKey($key)) { continue }
            $latency = 999999
            if ($null -ne $row.latency_ms) { try { $latency = [int][math]::Round([double]$row.latency_ms) } catch {} }
            $uptime = 50.0
            if ($null -ne $row.uptime_pct) { try { $uptime = [double]$row.uptime_pct } catch {} }
            elseif ($null -ne $row.uptime_24h) { try { $uptime = [double]$row.uptime_24h } catch {} }
            $country = [string]$(if ($row.country_code) { $row.country_code } else { $row.country })
            $seen[$key] = $true
            [void]$combined.Add([pscustomobject]@{
                protocol=$normalizedProtocol; ip=$ip; port=$portValue
                country_code=$country; latency_ms=$latency; uptime_percent=$uptime
                source='HProxy'
            })
        }
    } catch {
        # Continue to the secondary source below.
    }

    try {
        $proxyScrapeUrl = "https://cdn.jsdelivr.net/gh/ProxyScrape/free-proxy-list@main/proxies/protocols/$normalizedProtocol/data.json"
        $proxyScrapeRows = @(Invoke-RestMethod -Uri $proxyScrapeUrl -TimeoutSec 25)
        foreach ($row in $proxyScrapeRows) {
            $ip = [string]$row.ip
            $portValue = 0
            if (-not [int]::TryParse([string]$row.port, [ref]$portValue)) { continue }
            if ([string]::IsNullOrWhiteSpace($ip) -or $portValue -lt 1 -or $portValue -gt 65535) { continue }
            $key = $ip + ':' + $portValue
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            [void]$combined.Add([pscustomobject]@{
                protocol=$normalizedProtocol; ip=$ip; port=$portValue
                country_code=[string]$row.country_code
                latency_ms=[int]$row.latency_ms
                uptime_percent=[double]$row.uptime_percent
                source='ProxyScrape'
            })
        }
    } catch {
        if ($combined.Count -eq 0) { throw "HProxy and ProxyScrape proxy feeds are unavailable. $($_.Exception.Message)" }
    }

    return @($combined.ToArray())
}
function Read-ExactBytes([System.IO.Stream]$Stream,[int]$Length) {
    $buffer = New-Object byte[] $Length
    $offset = 0
    while ($offset -lt $Length) {
        $read = $Stream.Read($buffer,$offset,$Length-$offset)
        if ($read -le 0) { throw 'SOCKS5 reply was incomplete.' }
        $offset += $read
    }
    return ,$buffer
}

function Test-Socks5Udp($Candidate) {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $udp = $null
    try {
        $async = $tcp.BeginConnect([string]$Candidate.ip,[int]$Candidate.port,$null,$null)
        if (-not $async.AsyncWaitHandle.WaitOne(2500)) { throw 'TCP connection timeout.' }
        $tcp.EndConnect($async)
        $stream = $tcp.GetStream(); $stream.ReadTimeout=2500; $stream.WriteTimeout=2500
        [byte[]]$hello = @(5,1,0)
        $stream.Write($hello,0,$hello.Length)
        $greet = Read-ExactBytes $stream 2
        if ($greet[0] -ne 5 -or $greet[1] -ne 0) { throw 'SOCKS5 no-auth method unavailable.' }
        [byte[]]$associate = @(5,3,0,1,0,0,0,0,0,0)
        $stream.Write($associate,0,$associate.Length)
        $head = Read-ExactBytes $stream 4
        if ($head[0] -ne 5 -or $head[1] -ne 0) { throw 'UDP ASSOCIATE rejected.' }
        $relayAddress = $null; $portBytes = $null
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
                $resolved = [System.Net.Dns]::GetHostAddresses($domain) | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork }
                $relayAddress = $resolved | Select-Object -First 1
                $portBytes=@($tail[$len],$tail[$len+1])
            }
            4 { throw 'IPv6 UDP relay is not supported by this probe.' }
            default { throw 'Unknown relay address type.' }
        }
        if (-not $relayAddress -or $relayAddress.ToString() -eq '0.0.0.0') { $relayAddress=[System.Net.IPAddress]::Parse([string]$Candidate.ip) }
        $relayPort=([int]$portBytes[0] * 256) + [int]$portBytes[1]
        if ($relayPort -le 0) { throw 'Invalid UDP relay port.' }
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
        if ($reply.Length -lt 22 -or $reply[0] -ne 0 -or $reply[1] -ne 0 -or $reply[2] -ne 0) { throw 'No valid UDP DNS response.' }
        if ($reply[10] -ne $hi -or $reply[11] -ne $lo) { throw 'DNS response mismatch.' }
        return $true
    } catch { return $false }
    finally { if ($udp) { $udp.Dispose() }; if ($tcp) { $tcp.Close() } }
}

function Test-TcpPort([string]$HostName, [int]$Port, [int]$TimeoutMs=1200) {
    # Fast preflight: reject dead/closed public proxy ports before starting curl.
    $client = New-Object System.Net.Sockets.TcpClient
    $async = $null
    try {
        $async = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($async)
        return $true
    } catch {
        return $false
    } finally {
        if ($async -and $async.AsyncWaitHandle) {
            try { $async.AsyncWaitHandle.Close() } catch {}
        }
        try { $client.Close() } catch {}
    }
}

function Invoke-CurlProxyProbe($CurlPath,[string]$ProxyUrl,[string]$Url,[int]$TimeoutSec=7) {
    $stderrPath = [System.IO.Path]::GetTempFileName()
    try {
        $writeFormat = 'code=%{http_code};speed=%{speed_download};size=%{size_download};connect=%{time_connect}'
        $curlArgs = @('--silent','--show-error','--location','--connect-timeout','2','--max-time',[string]$TimeoutSec,'--proxy',$ProxyUrl,'--output','NUL','--write-out',$writeFormat,$Url)
        $output = & $CurlPath @curlArgs 2> $stderrPath
        $exitCode = $LASTEXITCODE
        $errorText = ''
        if (Test-Path -LiteralPath $stderrPath) {
            try { $stderrContent = [System.IO.File]::ReadAllText($stderrPath) } catch { $stderrContent = '' }
            if ($null -ne $stderrContent) { $errorText = ([string]$stderrContent).Trim() }
        }
        $outputText = ''
        if ($null -ne $output) { $outputText = (@($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine) }
        $raw = ([string]$outputText).Trim()
        # curl 60 / Schannel SEC_E_UNTRUSTED_ROOT is a certificate trust failure,
        # not proof that the SOCKS5 endpoint is offline. Never bypass TLS verification.
        $tlsCertificateError = ([int]$exitCode -eq 60 -or $errorText -match 'SEC_E_UNTRUSTED_ROOT|certificate.*not trusted|SSL certificate problem')
        if ($tlsCertificateError) { $script:TlsCertificateErrorCount++ }
        $match = [regex]::Match($raw,'code=(\d+);speed=([0-9]+(?:\.[0-9]+)?);size=([0-9]+(?:\.[0-9]+)?);connect=([0-9]+(?:\.[0-9]+)?)')
        if (-not $match.Success) {
            return [pscustomobject]@{ ExitCode=[int]$exitCode; HttpCode=0; Bps=0.0; Bytes=0.0; Connect=0.0; Error=$errorText; Parsed=$false; TlsCertificateError=[bool]$tlsCertificateError }
        }
        return [pscustomobject]@{
            ExitCode=[int]$exitCode
            HttpCode=[int]$match.Groups[1].Value
            Bps=[double]::Parse($match.Groups[2].Value,[Globalization.CultureInfo]::InvariantCulture)
            Bytes=[double]::Parse($match.Groups[3].Value,[Globalization.CultureInfo]::InvariantCulture)
            Connect=[double]::Parse($match.Groups[4].Value,[Globalization.CultureInfo]::InvariantCulture)
            Error=$errorText
            Parsed=$true
            TlsCertificateError=[bool]$tlsCertificateError
        }
    } finally {
        try { Remove-Item -LiteralPath $stderrPath -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Test-YouTubeAccess($Candidate) {
    # Verify this exact proxy. A TLS trust failure is inconclusive, not a YouTube block.
    # socks5h delegates DNS resolution to the proxy rather than the local network.
    $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if (-not $curl) { return [pscustomobject]@{ Works=$false; TlsCertificateError=$false; Detail='curl.exe not found' } }
    $proxyUrl = "socks5h://$($Candidate.IP):$($Candidate.Port)"
    $targets = @(
        'https://www.youtube.com/generate_204',
        'https://www.youtube.com/robots.txt'
    )
    $details = New-Object System.Collections.ArrayList
    $tlsCertificateError = $false
    foreach ($url in $targets) {
        $probe = Invoke-CurlProxyProbe $curl.Source $proxyUrl $url 4
        if ($probe.ExitCode -eq 0 -and $probe.Parsed -and $probe.HttpCode -ge 200 -and $probe.HttpCode -lt 400) {
            return [pscustomobject]@{ Works=$true; TlsCertificateError=$false; Detail="HTTP $($probe.HttpCode) from $url" }
        }
        if ($probe.TlsCertificateError) {
            $tlsCertificateError = $true
            $script:YouTubeTlsCertificateErrorCount++
        }
        $detail = if ($probe.Error) { $probe.Error } elseif ($probe.Parsed) { "HTTP $($probe.HttpCode)" } else { "curl exit $($probe.ExitCode)" }
        [void]$details.Add("$url : $detail")
    }
    return [pscustomobject]@{ Works=$false; TlsCertificateError=[bool]$tlsCertificateError; Detail=(@($details.ToArray()) -join ' | ') }
}

function Test-ProxySpeed($Candidate) {
    $script:LastError = $null
    if (-not (Test-TcpPort ([string]$Candidate.ip) ([int]$Candidate.port) 1800)) {
        $script:LastError = 'پورت TCP پروکسی از این شبکه قابل دسترسی نیست؛ سرور خاموش، بسته یا توسط شبکه مسدود است.'
        return $null
    }
    $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if (-not $curl) { $script:LastError = 'curl.exe پیدا نشد.'; return $null }
    $proxyUrl = "socks5h://$($Candidate.ip):$($Candidate.port)"

    # Try several independent download targets. A blocked speed-test host must not
    # cause a functioning SOCKS5 proxy to be reported as dead.
    $speedTargets = @(
        [pscustomobject]@{ Name='Cloudflare'; Url='https://speed.cloudflare.com/__down?bytes=1048576'; MinBytes=524288 },
        [pscustomobject]@{ Name='OVH'; Url='https://proof.ovh.net/files/1Mb.dat'; MinBytes=262144 },
        [pscustomobject]@{ Name='ThinkBroadband'; Url='https://ipv4.download.thinkbroadband.com/1MB.zip'; MinBytes=262144 }
    )
    $diagnostics = New-Object System.Collections.ArrayList
    $tlsCertificateErrors = 0
    foreach ($target in $speedTargets) {
        $probe = Invoke-CurlProxyProbe $curl.Source $proxyUrl $target.Url 7
        if ($probe.TlsCertificateError) { $tlsCertificateErrors++ }
        if ($probe.ExitCode -eq 0 -and $probe.Parsed -and $probe.HttpCode -ge 200 -and $probe.HttpCode -lt 300 -and $probe.Bytes -ge $target.MinBytes -and $probe.Bps -gt 0) {
            return [pscustomobject]@{
                Protocol=$Candidate.protocol; IP=$Candidate.ip; Port=$Candidate.port
                Country=$Candidate.country_code; Latency=[int]$Candidate.latency_ms
                Mbps=[math]::Round(($probe.Bps * 8 / 1000000),2); Uptime=$Candidate.uptime_percent
                DownloadedBytes=[int64]$probe.Bytes; UdpSupported=$null; SpeedMeasured=$true; SpeedSource=$target.Name
            }
        }
        $detail = if ($probe.Error) { $probe.Error } elseif ($probe.Parsed) { "HTTP $($probe.HttpCode), $([math]::Round($probe.Bytes)) bytes" } else { "curl exit $($probe.ExitCode)" }
        [void]$diagnostics.Add("$($target.Name): $detail")
    }

    # Connectivity-only fallback. If HTTPS works through the proxy but every
    # measurement host is blocked, keep the proxy as reachable with unknown speed.
    $connectTargets = @(
        'https://api.ipify.org/',
        'https://www.google.com/generate_204',
        'https://example.com/'
    )
    foreach ($url in $connectTargets) {
        $probe = Invoke-CurlProxyProbe $curl.Source $proxyUrl $url 5
        if ($probe.TlsCertificateError) { $tlsCertificateErrors++ }
        if ($probe.ExitCode -eq 0 -and $probe.Parsed -and $probe.HttpCode -ge 200 -and $probe.HttpCode -lt 400) {
            return [pscustomobject]@{
                Protocol=$Candidate.protocol; IP=$Candidate.ip; Port=$Candidate.port
                Country=$Candidate.country_code; Latency=[int]$Candidate.latency_ms
                Mbps=0.0; Uptime=$Candidate.uptime_percent
                DownloadedBytes=[int64]$probe.Bytes; UdpSupported=$null; SpeedMeasured=$false; SpeedSource='HTTPS connectivity only'
            }
        }
        $detail = if ($probe.Error) { $probe.Error } elseif ($probe.Parsed) { "HTTP $($probe.HttpCode)" } else { "curl exit $($probe.ExitCode)" }
        [void]$diagnostics.Add("$url : $detail")
    }

    if ($tlsCertificateErrors -gt 0) {
        $script:LastError = 'TCP پورت پروکسی پاسخ داد، اما curl خطای اعتبارسنجی گواهی TLS داد (SEC_E_UNTRUSTED_ROOT). پروکسی را مرده اعلام نمی‌کنیم؛ HTTPS تا زمان معتبر شدن زنجیره گواهی قابل تأیید نیست. اعتبارسنجی TLS عمداً غیرفعال نشده است.'
    } else {
        $script:LastError = (@($diagnostics.ToArray()) -join ' | ')
        if (-not $script:LastError) { $script:LastError = 'TCP port responded, but SOCKS5 HTTPS CONNECT could not be verified.' }
    }
    return $null
}

function Get-ParallelTcpPreflight($Candidates, [int]$ThrottleLimit=12, [int]$TimeoutMs=1200) {
    # Parallel TCP-only screening; HTTPS and YouTube checks remain per-proxy and authoritative.
    $pool = [RunspaceFactory]::CreateRunspacePool(1, $ThrottleLimit)
    $pool.Open()
    $pending = New-Object System.Collections.ArrayList
    $reachable = @{}
    try {
        foreach ($candidate in $Candidates) {
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $pool
            $scriptBlock = {
                param([string]$HostName, [int]$Port, [int]$WaitMs)
                $client = New-Object System.Net.Sockets.TcpClient
                $async = $null
                try {
                    $async = $client.BeginConnect($HostName, $Port, $null, $null)
                    if (-not $async.AsyncWaitHandle.WaitOne($WaitMs, $false)) { return $false }
                    $client.EndConnect($async)
                    return $true
                } catch { return $false }
                finally {
                    if ($async -and $async.AsyncWaitHandle) { try { $async.AsyncWaitHandle.Close() } catch {} }
                    try { $client.Close() } catch {}
                }
            }
            [void]$ps.AddScript($scriptBlock.ToString()).AddArgument([string]$candidate.ip).AddArgument([int]$candidate.port).AddArgument($TimeoutMs)
            $handle = $ps.BeginInvoke()
            [void]$pending.Add([pscustomobject]@{ Key=("$($candidate.ip):$($candidate.port)"); PowerShell=$ps; Handle=$handle })
        }
        foreach ($item in $pending) {
            try { $reachable[$item.Key] = [bool]$item.PowerShell.EndInvoke($item.Handle)[0] }
            catch { $reachable[$item.Key] = $false }
            finally { $item.PowerShell.Dispose() }
        }
    } finally {
        foreach ($item in $pending) {
            if ($item.PowerShell) { try { $item.PowerShell.Dispose() } catch {} }
        }
        $pool.Close()
        $pool.Dispose()
    }
    return @($Candidates | Where-Object { $reachable["$($_.ip):$($_.port)"] })
}

try {
    Write-ScanState 'Downloading proxy list...' 'Downloading public SOCKS5 list.' @()
    $all = @()
    $rows = Get-ProxyList 'socks5'
    foreach ($r in $rows) {
        if ($Port -gt 0 -and [int]$r.port -ne $Port) { continue }
        # An all-countries scan must not depend on localized UI labels or optional geo metadata.
        $countryFilter = ([string]$Country).Trim()
        $allCountryValues = @('', '*', 'all', 'all countries', 'همه کشورها', 'همهٔ کشورها', 'تمام کشورها', 'جهانی')
        if ($allCountryValues -notcontains $countryFilter.ToLowerInvariant() -and $allCountryValues -notcontains $countryFilter) {
            if ([string]::IsNullOrWhiteSpace([string]$r.country_code) -or ([string]$r.country_code -ne $countryFilter)) { continue }
        }
        # Do not discard unknown or slower public proxies here. Measure them locally
        # and rank by real connectivity/speed instead of trusting feed metadata.
        $all += [pscustomobject]@{ protocol='socks5'; ip=[string]$r.ip; port=[int]$r.port; country_code=[string]$r.country_code; latency_ms=[int]$r.latency_ms; uptime_percent=[double]$r.uptime_percent }
    }
    $candidates = @($all | Sort-Object latency_ms | Select-Object -First 18)
    if ($candidates.Count -eq 0) {
        if ($Port -gt 0) { throw "در فهرست عمومی فعلی هیچ سرور SOCKS5 با پورت $Port پیدا نشد. پورت دیگری را امتحان کن." }
        throw 'No suitable public SOCKS5 servers found.'
    }
    Write-ScanState "Fast TCP preflight (0/$($candidates.Count))..." "Checking up to $($candidates.Count) proxy ports concurrently before HTTPS tests." @()
    $beforePreflight = $candidates.Count
    $candidates = @(Get-ParallelTcpPreflight $candidates 12 1200)
    $removed = $beforePreflight - $candidates.Count
    if ($candidates.Count -eq 0) { throw 'هیچ‌یک از پورت‌های پروکسی در بررسی سریع TCP پاسخ نداد.' }
    Write-ScanState "Testing HTTPS (0/$($candidates.Count))..." "$($candidates.Count) TCP-responsive servers remain; $removed unreachable servers were skipped." @()
    $successful = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($c in $candidates) {
        $i++
        Write-ScanState "Testing proxy $i/$($candidates.Count) — $($c.ip):$($c.port)" "Testing $($c.ip):$($c.port)." @($successful.ToArray())
        $result = $null
        try {
            $result = Test-ProxySpeed $c
        } catch {
            $script:LastError = $_.Exception.Message
            $result = $null
        }
        if ($result) {
            [void]$successful.Add($result)
            if ($result.SpeedMeasured) {
                Write-ScanState "دانلود موفق: $($result.Mbps) Mbps" "دانلود از $($result.IP):$($result.Port) موفق بود؛ مقصد $($result.SpeedSource)، سرعت $($result.Mbps) Mbps." @($successful.ToArray())
            } else {
                Write-ScanState "پروکسی پاسخ داد؛ سرعت نامشخص" "تونل HTTPS از $($result.IP):$($result.Port) برقرار شد، اما مقصدهای سنجش سرعت در دسترس نبودند." @($successful.ToArray())
            }
        } else {
            Write-ScanState "Skipped unreachable/failed server: $($c.ip):$($c.port)" "سرور $($c.ip):$($c.port) قابل استفاده تشخیص داده نشد: $script:LastError" @($successful.ToArray())
        }
    }
    if ($successful.Count -eq 0) {
        if ($script:TlsCertificateErrorCount -gt 0) {
            throw 'اسکن به خطای اعتماد گواهی TLS رسید (curl 60 / SEC_E_UNTRUSTED_ROOT). این خطا به‌تنهایی ثابت نمی‌کند پروکسی خاموش است. Rahgozar برای امنیت، بررسی گواهی را دور نمی‌زند؛ گواهی/زنجیره اعتماد ویندوز یا گواهی‌ای که مسیر پروکسی ارائه می‌کند باید معتبر شود.'
        }
        throw 'هیچ‌یک از سرورهای عمومی از این شبکه اتصال SOCKS5 و HTTPS برقرار نکرد. ممکن است پورت‌های خروجی مسدود باشند یا پروکسی‌ها خاموش باشند. جزئیات هر مقصد در گزارش اسکن ثبت شده است؛ یک سرور خصوصی معتبر را هم می‌توانی دستی وارد کنی.'
    }
    $ranked = @($successful | Sort-Object @{Expression={ if ($_.SpeedMeasured) { 1 } else { 0 } }; Descending=$true}, @{Expression='Mbps'; Descending=$true}, @{Expression='Latency'; Ascending=$true})
    $top = @($ranked | Select-Object -First 5)

    # A generic speed-test success does not mean the proxy can reach YouTube.
    # Probe YouTube through the proxy before selecting it for the user.
    $youtubeCandidates = New-Object System.Collections.ArrayList
    $youtubeIndex = 0
    foreach ($r in $top) {
        $youtubeIndex++
        $r | Add-Member -NotePropertyName YouTubeSupported -NotePropertyValue $false -Force
        Write-ScanState "Testing YouTube $youtubeIndex/$($top.Count) — $($r.IP):$($r.Port)" "آزمایش دسترسی واقعی به YouTube از طریق $($r.IP):$($r.Port)..." @($successful.ToArray())
        $yt = Test-YouTubeAccess ([pscustomobject]@{ IP=$r.IP; Port=$r.Port })
        if ($yt.Works) {
            $r.YouTubeSupported = $true
            [void]$youtubeCandidates.Add($r)
            Write-ScanState 'YouTube test succeeded.' "دسترسی YouTube از طریق $($r.IP):$($r.Port) تأیید شد: $($yt.Detail)" @($successful.ToArray())
        } else {
            if ($yt.TlsCertificateError) {
                Write-ScanState 'YouTube TLS certificate could not be verified.' "آزمون YouTube برای $($r.IP):$($r.Port) به‌علت خطای اعتماد گواهی TLS نامشخص ماند؛ این نتیجه به معنی مسدود بودن YouTube یا خاموش بودن پروکسی نیست. | $($yt.Detail)" @($successful.ToArray())
            } else {
                Write-ScanState 'YouTube unavailable through this proxy.' "این پروکسی به YouTube دسترسی تأییدشده نداد: $($r.IP):$($r.Port) | $($yt.Detail)" @($successful.ToArray())
            }
        }
    }

    if ($youtubeCandidates.Count -eq 0) {
        $finalResults = @($successful.ToArray())
        if ($script:YouTubeTlsCertificateErrorCount -gt 0) {
            $message = 'آزمون YouTube برای یک یا چند پروکسی به خطای اعتماد گواهی TLS (curl 60 / SEC_E_UNTRUSTED_ROOT) رسید. بنابراین دسترسی YouTube قابل تأیید یا رد نیست؛ این خطا به‌تنهایی نشانه مسدود بودن YouTube یا خاموش بودن پروکسی نیست. نتیجه‌های اتصال عمومی حفظ شده‌اند. اعتبارسنجی TLS عمداً غیرفعال نشده است.'
            Write-ScanState 'YouTube test inconclusive: TLS trust error.' $message $finalResults $true $message $null
        } else {
            $message = 'هیچ‌یک از ۵ سرور برتر نتوانست اتصال HTTPS به YouTube را تأیید کند. این سرورها ممکن است برای سایت‌های دیگر کار کنند، اما دسترسی YouTube با آن‌ها تأیید نشد.'
            Write-ScanState 'No YouTube-capable proxy found.' $message $finalResults $true $message $null
        }
        exit 0
    }

    $udpBest = $null; $udpIndex = 0
    $udpCandidates = @($youtubeCandidates.ToArray() | Select-Object -First 3)
    foreach ($r in $udpCandidates) {
        $udpIndex++
        Write-ScanState "Checking UDP $udpIndex/$($udpCandidates.Count) — $($r.IP):$($r.Port)" "Checking UDP support for YouTube-compatible proxy $($r.IP):$($r.Port)." @($successful.ToArray())
        $probe = [pscustomobject]@{ ip=$r.IP; port=$r.Port }
        $r.UdpSupported = [bool](Test-Socks5Udp $probe)
        if ($r.UdpSupported) {
            Write-ScanState 'UDP test succeeded.' "UDP test succeeded for $($r.IP):$($r.Port)." @($successful.ToArray())
            if (-not $udpBest -or $r.Mbps -gt $udpBest.Mbps) { $udpBest = $r }
        } else {
            Write-ScanState 'UDP not confirmed.' "TCP works on $($r.IP):$($r.Port), but UDP was not confirmed." @($successful.ToArray())
        }
    }
    $best = if ($udpBest) { $udpBest } else { $youtubeCandidates.ToArray() | Sort-Object @{Expression={ if ($_.SpeedMeasured) { 1 } else { 0 } }; Descending=$true}, @{Expression='Mbps'; Descending=$true}, @{Expression='Latency'; Ascending=$true} | Select-Object -First 1 }
    $bestData = [pscustomobject]@{ type=$best.Protocol; host=$best.IP; port=$best.Port; country=$best.Country; speed=$best.Mbps; speed_measured=[bool]$best.SpeedMeasured; speed_source=[string]$best.SpeedSource; udp_supported=[bool]$best.UdpSupported; youtube_supported=$true }
    $finalResults = @($successful.ToArray())
    Write-ScanState $(if ($best.SpeedMeasured) { "Selected YouTube-capable proxy $($best.IP):$($best.Port) — $($best.Mbps) Mbps" } else { "Selected YouTube-capable proxy $($best.IP):$($best.Port) — speed unknown" }) $(if ($best.SpeedMeasured) { "پروکسی سازگار با YouTube انتخاب شد: $($best.IP):$($best.Port) | $($best.Mbps) Mbps." } else { "پروکسی به YouTube وصل شد، اما سرعت دانلود آن قابل‌اندازه‌گیری نبود." }) $finalResults $true $null $bestData

} catch {
    Write-ScanState 'Scan completed with error.' $_.Exception.Message @() $true $_.Exception.Message $null
}
