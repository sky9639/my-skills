<#
.SYNOPSIS
    Windows Home Network Segmented Diagnostic Script (v2.2)
.DESCRIPTION
    Read-only diagnostic tool checking physical link speed, wired-vs-WiFi priority,
    NIC error frames, Wi-Fi radio & enterprise metrics, Windows TCP Auto-Tuning / shapers / EEE,
    3-way contrast pings, optional -Watch P95/P99 tail-latency mode, DNS latency comparison,
    background traffic snapshot, real IPv6 reachability, MTU blackhole, 4-hop traceroute,
    and proxy/VPN state.
.EXAMPLE
    .\diagnose_win.ps1
    .\diagnose_win.ps1 -Quick
    .\diagnose_win.ps1 -Watch 30
    .\diagnose_win.ps1 -Lan
    .\diagnose_win.ps1 -MainGW 192.168.31.1 -ChildIP 192.168.31.33 -NasIP 192.168.31.36
#>

param(
    [switch]$Quick,
    [switch]$Lan,
    [int]$Watch = 0,
    [string]$MainGW = "",
    [string]$ChildIP = "",
    [string]$NasIP = ""
)

$ErrorActionPreference = "SilentlyContinue"

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " WiFidoctor Home Network Report (Win v2.2)" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "Time (Local)     : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "OS Version       : $([System.Environment]::OSVersion.VersionString)"

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 1. Active Route & Interface" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

$defaultRoute = Get-NetRoute -DestinationPrefix "0.0.0.0/0" | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
$activeIfIndex = $defaultRoute.InterfaceIndex
$activeIfAlias = $defaultRoute.InterfaceAlias
if ([string]::IsNullOrWhiteSpace($MainGW)) {
    $MainGW = $defaultRoute.NextHop
}

Write-Host "Active Interface : $activeIfAlias (Index: $activeIfIndex)"
Write-Host "Default Gateway  : $MainGW"

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 2. Physical Layer, Windows TCP & Wi-Fi" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

$linkWarn = $false
$corpWifi = $false
$wiredUnused = $false
$wiredAdapterName = ""
$adapters = Get-NetAdapter | Where-Object { $_.Status -eq "Up" }
$activeAdapter = $adapters | Where-Object { $_.ifIndex -eq $activeIfIndex } | Select-Object -First 1

foreach ($ad in $adapters) {
    $ip4 = (Get-NetIPAddress -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
    $primaryTag = if ($ad.ifIndex -eq $activeIfIndex) { " [PRIMARY]" } else { "" }
    Write-Host "--- $($ad.Name)$primaryTag ($($ad.InterfaceDescription)) ---"
    Write-Host "  IPv4       : $ip4"
    Write-Host "  LinkSpeed  : $($ad.LinkSpeed)"
    if ($ad.LinkSpeed -match "^100 Mbps$") {
        Write-Host "  [WARN] Negotiated at 100 Mbps! Check 4-wire flat/Cat5 cable or 100M port." -ForegroundColor Yellow
        $linkWarn = $true
    } elseif ($ad.LinkSpeed -match "Gbps") {
        Write-Host "  [OK] Gigabit+ physical link negotiated." -ForegroundColor Green
    }
    if ($ad.ifIndex -ne $activeIfIndex -and $ip4 -and $ad.InterfaceDescription -notmatch "Wi-Fi|Wireless|WLAN|Bluetooth|Virtual|Loopback|TUN|TAP|WireGuard|Tailscale|Hyper-V") {
        if ($activeAdapter -and $activeAdapter.InterfaceDescription -match "Wi-Fi|Wireless|WLAN") {
            $wiredUnused = $true
            $wiredAdapterName = $ad.Name
        }
    }
}
if ($wiredUnused) {
    Write-Host "  [WARN] Wired adapter '$wiredAdapterName' is Up with IP, but default route is still on Wi-Fi ($activeIfAlias)! Check adapter metric/priority." -ForegroundColor Yellow
}

$wlan = netsh wlan show interfaces 2>$null
if ($wlan -and ($wlan -match "State\s*:\s*connected|状态\s*:\s*已连接")) {
    Write-Host "--- Wi-Fi Radio Details ---"
    $wlan | Select-String -Pattern "Name|名称|Radio type|无线电类型|Authentication|身份验证|Channel|信道|Receive rate|接收速率|Transmit rate|传输速率|Signal|信号" | ForEach-Object {
        Write-Host "  $($_.Line.Trim())"
    }
    if ($wlan -match "Enterprise|802\.1X") {
        $corpWifi = $true
        Write-Host "  [INFO] Enterprise/802.1X Wi-Fi detected: skip home modem/router tips; focus on DNS, proxy, IPv6, and local upload." -ForegroundColor Cyan
    }
}

# Windows-specific checks: TCP Auto-Tuning, Traffic Shapers, EEE
$tcpAutoTuneDisabled = $false
$tcpGlobal = netsh interface tcp show global 2>$null
if ($tcpGlobal) {
    $autoLine = ($tcpGlobal | Select-String -Pattern "Auto-Tuning|自动调节级别" | Select-Object -First 1).Line
    if ($autoLine) {
        Write-Host "TCP Auto-Tuning  : $($autoLine.Trim())"
        if ($autoLine -match "disabled|已禁用") {
            $tcpAutoTuneDisabled = $true
            Write-Host "  [WARN] Windows TCP Auto-Tuning is DISABLED! Single-thread throughput may cap badly. Fix: netsh int tcp set global autotuninglevel=normal" -ForegroundColor Yellow
        }
    }
}
$shaperServices = Get-Service | Where-Object { $_.Status -eq "Running" -and ($_.Name -match "Killer|SmartByte|cFos|Dragon|GameFirst" -or $_.DisplayName -match "Killer|SmartByte|cFos|Dragon|GameFirst") }
if ($shaperServices) {
    Write-Host "  [WARN] Active Traffic Shaper Service: $(($shaperServices | ForEach-Object { $_.DisplayName }) -join ', ')" -ForegroundColor Yellow
}
if ($activeIfAlias) {
    $eeeProp = Get-NetAdapterAdvancedProperty -Name $activeIfAlias 2>$null | Where-Object { $_.DisplayName -match "Energy[- ]Efficient|EEE|节能以太网" -and $_.DisplayValue -match "Enabled|启用" }
    if ($eeeProp) {
        Write-Host "  [INFO] Energy-Efficient Ethernet (EEE) Enabled on $activeIfAlias (can add latency spikes on some docks/switches)."
    }
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 3. Segmented Ping & 3-Way Contrast" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

$worstStatus = "OK"
$pingCount = if ($Quick) { 4 } else { 15 }
$contrastCount = if ($Quick) { 3 } else { 5 }
$script:gwPingStatus = "UNKNOWN"
$script:pubPingStatus = "OK"
$script:pubReachable = $false
$script:pubAvgMs = 0.0
$script:pubLossPct = 100.0
$script:pub2AvgMs = 0.0
$script:pub2LossPct = 100.0
$script:intlAvgMs = 0.0
$script:intlLossPct = 100.0

function Invoke-SegmentedPing {
    param(
        [string]$Label,
        [string]$Target,
        [double]$WarnAvg,
        [double]$WarnStd,
        [string]$Role = "other",
        [int]$CountOverride = 0
    )
    $cnt = if ($CountOverride -gt 0) { $CountOverride } else { $pingCount }
    Write-Host "--- $Label ($Target) ---"
    $pinger = New-Object System.Net.NetworkInformation.Ping
    $rtts = @()
    $lost = 0
    for ($i = 0; $i -lt $cnt; $i++) {
        try {
            $reply = $pinger.Send($Target, 1500)
            if ($reply.Status -eq "Success") {
                $rtts += [double]$reply.RoundtripTime
            } else {
                $lost++
            }
        } catch {
            $lost++
        }
        Start-Sleep -Milliseconds 150
    }
    $lossPct = [math]::Round(($lost / [double]$cnt) * 100, 1)
    if ($rtts.Count -eq 0) {
        Write-Host "  [FAIL] Ping unreachable ($Target), 100% packet loss." -ForegroundColor Red
        if ($Role -eq "gw") { $script:gwPingStatus = "RED"; $script:worstStatus = "FAIL" }
        if ($Role -eq "pub") { $script:pubPingStatus = "RED"; $script:pubLossPct = 100.0; $script:worstStatus = "FAIL" }
        if ($Role -eq "pub2") { $script:pub2LossPct = 100.0 }
        if ($Role -eq "intl") { $script:intlLossPct = 100.0 }
        return
    }
    $avg = [math]::Round(($rtts | Measure-Object -Average).Average, 2)
    $min = [math]::Round(($rtts | Measure-Object -Minimum).Minimum, 2)
    $max = [math]::Round(($rtts | Measure-Object -Maximum).Maximum, 2)
    $variance = ($rtts | ForEach-Object { [math]::Pow($_ - $avg, 2) } | Measure-Object -Average).Average
    $std = [math]::Round([math]::Sqrt($variance), 2)

    if ($Role -eq "pub") { $script:pubReachable = $true; $script:pubAvgMs = $avg; $script:pubLossPct = $lossPct }
    if ($Role -eq "pub2") { $script:pub2AvgMs = $avg; $script:pub2LossPct = $lossPct }
    if ($Role -eq "intl") { $script:intlAvgMs = $avg; $script:intlLossPct = $lossPct }

    Write-Host "  Packets: $cnt, Lost: $lost ($lossPct%)"
    Write-Host "  RTT min/avg/max/jitter = $min / $avg / $max / $std ms"

    $segState = "OK"
    if ($lossPct -ge 5 -or $avg -ge ($WarnAvg * 3) -or $std -ge ($WarnStd * 3)) {
        Write-Host "  [RED] Severe latency, jitter, or packet loss detected!" -ForegroundColor Red
        $segState = "RED"
        if ($Role -in @("gw","pub","other")) { $script:worstStatus = "RED" }
    } elseif ($lossPct -gt 0 -or $avg -gt $WarnAvg -or $std -gt $WarnStd) {
        Write-Host "  [WARN] Elevated latency/jitter (above ${WarnAvg}ms avg or ${WarnStd}ms jitter)." -ForegroundColor Yellow
        $segState = "WARN"
        if ($script:worstStatus -eq "OK" -and $Role -in @("gw","pub","other")) { $script:worstStatus = "WARN" }
    } else {
        Write-Host "  [OK] Healthy segment." -ForegroundColor Green
    }
    if ($Role -eq "gw") { $script:gwPingStatus = $segState }
    if ($Role -eq "pub") { $script:pubPingStatus = $segState }
}

if (-not [string]::IsNullOrWhiteSpace($ChildIP)) { Invoke-SegmentedPing "Segment 1A: Child Router" $ChildIP 3 1.5 "other" }
if (-not [string]::IsNullOrWhiteSpace($NasIP))   { Invoke-SegmentedPing "Segment 1B: Local NAS" $NasIP 3 1.5 "other" }
if (-not [string]::IsNullOrWhiteSpace($MainGW))  { Invoke-SegmentedPing "Segment 2: Main Router / Gateway" $MainGW 5 2.5 "gw" }
Invoke-SegmentedPing "Segment 3A: AliDNS (Domestic Baseline)" "223.5.5.5" 35 10 "pub"
Invoke-SegmentedPing "Segment 3B: DNSPod (Cross-Carrier Contrast)" "119.29.29.29" 60 15 "pub2" $contrastCount
Invoke-SegmentedPing "Segment 3C: Cloudflare (International Contrast)" "1.1.1.1" 150 30 "intl" $contrastCount

$crossNetWarn = ($script:pubLossPct -lt 5 -and $script:pubAvgMs -lt 50 -and ($script:pub2LossPct -ge 10 -or $script:pub2AvgMs -ge 100))
$intlCongestWarn = ($script:pubLossPct -lt 5 -and $script:pubAvgMs -lt 50 -and ($script:intlLossPct -ge 10 -or $script:intlAvgMs -ge 180))
if ($crossNetWarn) {
    Write-Host "  [INFO] Cross-carrier contrast elevated (223.5.5.5=$($script:pubAvgMs)ms vs 119.29.29.29=$($script:pub2AvgMs)ms, loss=$($script:pub2LossPct)%)." -ForegroundColor Yellow
}
if ($intlCongestWarn) {
    Write-Host "  [INFO] Domestic baseline healthy ($($script:pubAvgMs)ms), international 1.1.1.1 elevated ($($script:intlAvgMs)ms, loss=$($script:intlLossPct)%)." -ForegroundColor Cyan
}

$watchSummary = ""
$watchSpike = $false
if ($Watch -gt 0) {
    Write-Host ""
    Write-Host "--- Long-Tail Watch (-Watch ${Watch}s, 500ms P95/P99) ---" -ForegroundColor Cyan
    $watchSamples = $Watch * 2
    $gwWatch = @()
    $pubWatch = @()
    $gwLostW = 0
    $pubLostW = 0
    $pObj = New-Object System.Net.NetworkInformation.Ping
    for ($i = 0; $i -lt $watchSamples; $i++) {
        if (-not [string]::IsNullOrWhiteSpace($MainGW)) {
            try {
                $rG = $pObj.Send($MainGW, 1000)
                if ($rG.Status -eq "Success") { $gwWatch += [double]$rG.RoundtripTime } else { $gwLostW++ }
            } catch { $gwLostW++ }
        }
        try {
            $rP = $pObj.Send("223.5.5.5", 1000)
            if ($rP.Status -eq "Success") { $pubWatch += [double]$rP.RoundtripTime } else { $pubLostW++ }
        } catch { $pubLostW++ }
        Start-Sleep -Milliseconds 500
    }
    function Format-WatchStat([string]$Name, [double[]]$Arr, [int]$LostCnt, [int]$TotalCnt) {
        $lPct = [math]::Round(($LostCnt / [double]$TotalCnt) * 100, 1)
        if ($Arr.Count -eq 0) { return "$Name`: 100% loss" }
        $sorted = $Arr | Sort-Object
        $n = $sorted.Count
        $p95Idx = [math]::Max(0, [math]::Min($n - 1, [int][math]::Ceiling($n * 0.95) - 1))
        $p99Idx = [math]::Max(0, [math]::Min($n - 1, [int][math]::Ceiling($n * 0.99) - 1))
        $avgW = [math]::Round(($sorted | Measure-Object -Average).Average, 1)
        $spikesW = ($sorted | Where-Object { $_ -ge 100 }).Count
        if ($spikesW -gt 0 -or $lPct -ge 3) { $script:watchSpike = $true }
        return "$Name ($($Arr.Count)/$TotalCnt, loss $lPct%): min=$($sorted[0]) avg=$avgW P95=$($sorted[$p95Idx]) P99=$($sorted[$p99Idx]) max=$($sorted[$n-1]) ms (spikes>=100ms: $spikesW)"
    }
    if (-not [string]::IsNullOrWhiteSpace($MainGW)) {
        $gLine = Format-WatchStat "GW($MainGW)" $gwWatch $gwLostW $watchSamples
        Write-Host "  $gLine"
        $watchSummary += "$gLine; "
    }
    $pLine = Format-WatchStat "Public(223.5.5.5)" $pubWatch $pubLostW $watchSamples
    Write-Host "  $pLine"
    $watchSummary += $pLine
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 4. DNS Latency & Configuration" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

$dnsStatus = "OK"
$dnsSummary = "Healthy"
if ($activeIfIndex) {
    $dnsServers = (Get-DnsClientServerAddress -InterfaceIndex $activeIfIndex -AddressFamily IPv4).ServerAddresses
    Write-Host "DNS Servers      : $($dnsServers -join ', ')"
}

$sysDnsOk = $false
$sysDnsMs = 0
$aliDnsOk = $false
$aliDnsMs = 0
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resSys = Resolve-DnsName -Name "www.baidu.com" -Type A -DnsOnly -ErrorAction Stop
    $sw.Stop()
    if ($resSys) {
        $sysDnsOk = $true
        $sysDnsMs = [int][math]::Round($sw.Elapsed.TotalMilliseconds)
    }
} catch {}
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resAli = Resolve-DnsName -Name "www.baidu.com" -Type A -Server "223.5.5.5" -DnsOnly -ErrorAction Stop
    $sw.Stop()
    if ($resAli) {
        $aliDnsOk = $true
        $aliDnsMs = [int][math]::Round($sw.Elapsed.TotalMilliseconds)
    }
} catch {}

$sysText = if ($sysDnsOk) { "${sysDnsMs} ms" } else { "FAILED" }
$aliText = if ($aliDnsOk) { "${aliDnsMs} ms" } else { "FAILED" }
Write-Host "DNS Resolve Time : System=$sysText vs 223.5.5.5=$aliText"
if (-not $sysDnsOk -and $aliDnsOk) {
    $dnsStatus = "RED"
    $dnsSummary = "System DNS failed while 223.5.5.5 succeeded (${aliDnsMs} ms)"
    Write-Host "  [RED] $dnsSummary" -ForegroundColor Red
} elseif ($sysDnsOk -and $aliDnsOk) {
    $diff = $sysDnsMs - $aliDnsMs
    if ($diff -gt 200 -or $sysDnsMs -ge 300) {
        $dnsStatus = "RED"
        $dnsSummary = "System DNS slow (${sysDnsMs} ms vs 223.5.5.5 ${aliDnsMs} ms, +${diff} ms)"
        Write-Host "  [RED] $dnsSummary" -ForegroundColor Red
    } elseif ($diff -gt 100) {
        $dnsStatus = "WARN"
        $dnsSummary = "System DNS elevated (${sysDnsMs} ms vs 223.5.5.5 ${aliDnsMs} ms, +${diff} ms)"
        Write-Host "  [WARN] $dnsSummary" -ForegroundColor Yellow
    } else {
        $dnsSummary = "OK (${sysDnsMs} ms vs 223.5.5.5 ${aliDnsMs} ms)"
    }
} elseif ($sysDnsOk) {
    if ($sysDnsMs -ge 300) {
        $dnsStatus = "RED"
        $dnsSummary = "System DNS slow ${sysDnsMs} ms (223.5.5.5 direct blocked)"
    } elseif ($sysDnsMs -ge 150) {
        $dnsStatus = "WARN"
        $dnsSummary = "System DNS elevated ${sysDnsMs} ms (223.5.5.5 direct blocked)"
    } else {
        $dnsSummary = "System DNS ${sysDnsMs} ms (223.5.5.5 direct blocked)"
    }
} else {
    $dnsStatus = "WARN"
    $dnsSummary = "DNS lookup timed out or restricted"
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 5. Proxy, VPN, Error Frames & Background (1s)" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

$proxyReg = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
Write-Host "System Proxy     : Enable=$($proxyReg.ProxyEnable), Server=$($proxyReg.ProxyServer)"
Write-Host "Proxy Bypass     : $($proxyReg.ProxyOverride)"

$vpnAdapters = Get-NetAdapter | Where-Object { $_.InterfaceDescription -match "TUN|TAP|WireGuard|Tailscale|Clash|Mihomo|v2ray|OpenVPN" -and $_.Status -eq "Up" }
if ($vpnAdapters) {
    Write-Host "Active VPN/TUN   : $(($vpnAdapters | ForEach-Object { $_.Name }) -join ', ')"
} else {
    Write-Host "Active VPN/TUN   : None detected"
}
$hasProxyOrVpn = ($proxyReg.ProxyEnable -eq 1) -or ($null -ne $vpnAdapters -and $vpnAdapters.Count -gt 0)

$bgTxHigh = $false
$nicErrWarn = $false
$bgRxMbps = 0.0
$bgTxMbps = 0.0
$inErrTotal = 0
$outErrTotal = 0
$dInErr = 0
$dOutErr = 0
if ($activeIfAlias) {
    $st1 = Get-NetAdapterStatistics -Name $activeIfAlias 2>$null
    Start-Sleep -Seconds 1
    $st2 = Get-NetAdapterStatistics -Name $activeIfAlias 2>$null
    if ($st1 -and $st2) {
        $dRx = [math]::Max(0, [double]($st2.ReceivedBytes - $st1.ReceivedBytes))
        $dTx = [math]::Max(0, [double]($st2.SentBytes - $st1.SentBytes))
        $bgRxMbps = [math]::Round(($dRx * 8.0) / 1000000.0, 2)
        $bgTxMbps = [math]::Round(($dTx * 8.0) / 1000000.0, 2)
        $inErrTotal = $st2.InboundPacketErrors
        $outErrTotal = $st2.OutboundPacketErrors
        $dInErr = [math]::Max(0, ($st2.InboundPacketErrors - $st1.InboundPacketErrors))
        $dOutErr = [math]::Max(0, ($st2.OutboundPacketErrors - $st1.OutboundPacketErrors))
        Write-Host "Background Rate  : $activeIfAlias RX=${bgRxMbps} Mbps, TX=${bgTxMbps} Mbps"
        Write-Host "Packet Errors    : InboundPacketErrors=$inErrTotal (+$dInErr), OutboundPacketErrors=$outErrTotal (+$dOutErr)"
        if ($bgTxMbps -ge 1.5) {
            $bgTxHigh = $true
            Write-Host "  [WARN] High background upload detected (${bgTxMbps} Mbps) — may saturate home uplink & trigger Bufferbloat!" -ForegroundColor Yellow
        }
        if ($dInErr -gt 0 -or $dOutErr -gt 0 -or ($inErrTotal + $outErrTotal) -ge 50) {
            $nicErrWarn = $true
            Write-Host "  [WARN] NIC packet errors detected — possible bad cable/RJ45/USB dock causing single-stream drops." -ForegroundColor Yellow
        }
    }
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 6. IPv6 Reachability, MTU & 4-Hop Trace" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

$ipv6Status = "NONE"
$ipv6Blackhole = $false
if ($activeIfIndex) {
    $v6List = Get-NetIPAddress -InterfaceIndex $activeIfIndex -AddressFamily IPv6 | Where-Object {
        $_.IPAddress -notmatch "^fe80:" -and $_.IPAddress -notmatch "^fd" -and $_.IPAddress -notmatch "^fc"
    }
    if ($v6List) {
        foreach ($v6 in $v6List) {
            $parts = $v6.IPAddress.Split(":")
            $prefix = ($parts[0..([math]::Min(3, $parts.Length - 1))] -join ":")
            Write-Host "Global IPv6      : ${prefix}:xxxx:xxxx:xxxx:xxxx (masked)"
        }
        $v6Ping = New-Object System.Net.NetworkInformation.Ping
        $v6Ok = 0
        for ($i = 0; $i -lt 3; $i++) {
            try {
                $r6 = $v6Ping.Send("2400:3200::1", 1000)
                if ($r6.Status -eq "Success") { $v6Ok++ }
            } catch {}
        }
        if ($v6Ok -gt 0) {
            $ipv6Status = "OK"
            Write-Host "IPv6 Connectivity: [OK] 2400:3200::1 reachable ($v6Ok/3)" -ForegroundColor Green
        } else {
            $ipv6Status = "BLACKHOLE"
            $ipv6Blackhole = $true
            Write-Host "IPv6 Connectivity: [RED] IPv6 Blackhole! Global IPv6 exists but 2400:3200::1 unreachable." -ForegroundColor Red
        }
    } else {
        Write-Host "Global IPv6      : None on primary interface"
    }
}

$mtuStatus = "OK"
$mtuBlackhole = $false
if ($script:pubReachable) {
    $mtuPinger = New-Object System.Net.NetworkInformation.Ping
    $mtuOpts = New-Object System.Net.NetworkInformation.PingOptions(128, $true)
    $buf1464 = New-Object byte[] 1464
    $buf1400 = New-Object byte[] 1400
    $ok1464 = $false
    $ok1400 = $false
    for ($i = 0; $i -lt 2; $i++) {
        try { if (($mtuPinger.Send("223.5.5.5", 1000, $buf1464, $mtuOpts)).Status -eq "Success") { $ok1464 = $true } } catch {}
    }
    if ($ok1464) {
        Write-Host "MTU Probe        : [OK] DF 1464B + 28B = 1492B passed to 223.5.5.5" -ForegroundColor Green
    } else {
        for ($i = 0; $i -lt 2; $i++) {
            try { if (($mtuPinger.Send("223.5.5.5", 1000, $buf1400, $mtuOpts)).Status -eq "Success") { $ok1400 = $true } } catch {}
        }
        if ($ok1400) {
            $mtuStatus = "BLACKHOLE"
            $mtuBlackhole = $true
            Write-Host "MTU Probe        : [RED] MTU Blackhole (DF 1464B failed, 1400B passed)!" -ForegroundColor Red
        } else {
            $mtuStatus = "WARN"
            Write-Host "MTU Probe        : [WARN] Large DF ICMP (1464B/1400B) dropped." -ForegroundColor Yellow
        }
    }
}

$natState = "UNKNOWN"
$rfc1918Hops = @()
$cgnatSeen = $false
$nonPrivHops = 0
$trOut = tracert -d -h 4 -w 800 223.5.5.5 2>$null
if ($trOut) {
    Write-Host "--- First 4 Hops Traceroute (223.5.5.5) ---"
    foreach ($line in $trOut) {
        if ($line -match "^\s*(\d+)\s+.*\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\b") {
            $hopNum = $matches[1]
            $ip = $matches[2]
            $o = $ip.Split(".") | ForEach-Object { [int]$_ }
            if ($o[0] -eq 10 -or ($o[0] -eq 192 -and $o[1] -eq 168) -or ($o[0] -eq 172 -and $o[1] -ge 16 -and $o[1] -le 31)) {
                if ($rfc1918Hops -notcontains $ip) { $rfc1918Hops += $ip }
                Write-Host "  Hop ${hopNum}: $ip (Private)"
            } elseif ($o[0] -eq 100 -and $o[1] -ge 64 -and $o[1] -le 127) {
                $cgnatSeen = $true
                $nonPrivHops++
                Write-Host "  Hop ${hopNum}: $ip (ISP CGNAT)"
            } else {
                $nonPrivHops++
                Write-Host "  Hop ${hopNum}: $($o[0]).$($o[1]).$($o[2]).xxx (Public)"
            }
        } elseif ($line -match "^\s*(\d+)\s+\*\s+\*\s+\*") {
            Write-Host "  $($line.Trim())"
        }
    }
    if ($rfc1918Hops.Count -ge 2) {
        $natState = "DOUBLE_NAT"
        Write-Host "  [WARN] Suspected Double NAT ($($rfc1918Hops.Count) private hops) — modem likely NOT bridged; do NOT switch router to PPPoE." -ForegroundColor Yellow
    } elseif ($rfc1918Hops.Count -eq 1 -and $nonPrivHops -ge 1) {
        $natState = "SINGLE_NAT"
        Write-Host "  [OK] Single NAT path detected." -ForegroundColor Green
    } else {
        $natState = "HIDDEN"
    }
    if ($cgnatSeen) {
        Write-Host "  [INFO] Carrier CGNAT (100.64.x.x) detected."
    }
}

if ($Lan) {
    Write-Host ""
    Write-Host "==========================================" -ForegroundColor Cyan
    Write-Host " 6B. LAN Active Devices (-Lan, Masked)" -ForegroundColor Cyan
    Write-Host "==========================================" -ForegroundColor Cyan
    $neighbors = Get-NetNeighbor -AddressFamily IPv4 | Where-Object {
        $_.State -in @("Reachable", "Stale", "Permanent") -and
        $_.IPAddress -notmatch "\.255$" -and
        $_.IPAddress -notmatch "^(224|239|255)\." -and
        $_.LinkLayerAddress -and
        $_.LinkLayerAddress -ne "FF-FF-FF-FF-FF-FF"
    }
    $devCount = 0
    foreach ($nb in $neighbors) {
        $macNorm = ($nb.LinkLayerAddress -replace "-", ":").ToUpper()
        $parts = $macNorm.Split(":")
        if ($parts.Length -lt 3) { continue }
        $oui = "$($parts[0]):$($parts[1]):$($parts[2])"
        $secondChar = $parts[0].Substring(1, 1)
        $vendor = if ($secondChar -match "[26AE]") {
            "移动/隐私设备(随机MAC)"
        } elseif ($oui -match "^(64:64:4A|00:9E:C8|28:6C:07|34:CE:00|78:11:DC|50:64:2B|8C:BE:BE|C4:0B:CB|9C:9D:7E|F0:B4:29)$") {
            "小米/Redmi"
        } elseif ($oui -match "^(00:E0:FC|48:46:FB|88:CE:FA|D4:6A:A8|E0:24:7F|10:44:00|28:3C:E4|A4:CA:A0|70:8C:B6)$") {
            "华为/荣耀"
        } elseif ($oui -match "^(C8:80:6D|C8:5C:CC|F0:18:98|A4:83:E7|3C:06:30|14:7D:DA|AC:BC:32|BC:92:6B|88:66:5A|D0:81:7A)$") {
            "Apple"
        } elseif ($oui -match "^(C4:12:34|50:C7:BF|EC:17:2F|D8:07:B6|1C:3B:F3|B0:95:8E|84:16:F9)$") {
            "TP-Link"
        } elseif ($oui -match "^(00:11:32|90:09:D0)$") {
            "群晖 Synology NAS"
        } else {
            "其他设备"
        }
        $devCount++
        Write-Host ("  {0,-15}  {1}:xx:xx:xx  [{2}]" -f $nb.IPAddress, $oui, $vendor)
    }
    Write-Host "Total active LAN neighbors: $devCount"
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host " 7. 自动体检结论与下一步建议" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
$phyLight = if ($linkWarn) {
    "[RED] 检测到 100 Mbps 百兆协商，网速将被锁死在 ~94 Mbps"
} elseif ($wiredUnused) {
    "[WARN] 插着有线 ($wiredAdapterName) 但默认路由仍在 Wi-Fi ($activeIfAlias)"
} elseif ($nicErrWarn) {
    "[RED] 网卡出现错误帧 (In=$inErrTotal/Out=$outErrTotal, +$dInErr/+$dOutErr)，疑似伪千兆掉包"
} elseif ($corpWifi) {
    "[CORP] 企业/802.1X Wi-Fi ($activeIfAlias)，免改家用光猫/路由建议"
} else {
    "[GREEN] 物理链路正常 ($activeIfAlias, Errors=$inErrTotal/$outErrTotal)"
}

$gwLight = switch ($script:gwPingStatus) {
    "RED" { "[RED] 到网关延迟/抖动严重，瓶颈在家里 Wi-Fi 或 Mesh 回程" }
    "WARN" { "[WARN] 到网关有轻度波动，留意 Wi-Fi 频段或跨房衰减" }
    "UNKNOWN" { "[WARN] 未识别直连网关（可能被 VPN/TUN 接管）" }
    default { "[GREEN] 到主路由网关稳定 ($MainGW)" }
}
$pubLight = if ($script:pubPingStatus -eq "RED") {
    "[RED] 公网出口丢包或高延迟，查宽带/光猫/代理节点"
} elseif ($hasProxyOrVpn) {
    "[WARN] 公网可通，但系统代理或 VPN 隧道已开启（国内 $($script:pubAvgMs)ms / 跨网 $($script:pub2AvgMs)ms / 国际 $($script:intlAvgMs)ms）"
} else {
    "[GREEN] 三路连通稳定（223.5.5.5 $($script:pubAvgMs)ms | 跨网 $($script:pub2AvgMs)ms | 国际 $($script:intlAvgMs)ms）"
}

Write-Host "物理层（网线/网卡）：$phyLight"
Write-Host "局域网网关（路由/Mesh）：$gwLight"
Write-Host "公网出口与对照：$pubLight"
Write-Host "DNS 解析（对比 223.5.5.5）：[$dnsStatus] $dnsSummary"
Write-Host "本机后台流量：下行 $bgRxMbps / 上行 $bgTxMbps Mbps$(if ($bgTxHigh) { ' (WARN: 后台持续上传)' } else { '' })"
Write-Host "IPv6 / MTU / NAT：IPv6=$ipv6Status | MTU=$mtuStatus | NAT=$natState | TCPAutoTune=$(if ($tcpAutoTuneDisabled) { 'DISABLED' } else { 'OK' })"
if ($watchSummary) { Write-Host "长时尾延迟：$watchSummary" }
Write-Host ""
Write-Host "【白话诊断】" -ForegroundColor Yellow
if ($linkWarn) {
    Write-Host "  真凶大概率在 4 芯网线或光猫/路由器百兆口（协商 100 Mbps）。"
} elseif ($wiredUnused) {
    Write-Host "  电脑插着有线网口 ($wiredAdapterName) 却仍走 Wi-Fi 上网，调整网卡跃点数即可立刻切回有线。"
} elseif ($nicErrWarn) {
    Write-Host "  物理层正在持续丢错误帧（伪千兆），多为劣质网线、水晶头接触不良或 USB 网卡掉帧，单线程吞吐会暴跌。"
} elseif ($tcpAutoTuneDisabled) {
    Write-Host "  Windows TCP 接收窗口自动调节被禁用，会严重限制单线程高带宽下载。"
} elseif ($ipv6Blackhole) {
    Write-Host "  发现 IPv6 黑洞：拿到公网 IPv6 地址但外网不通，浏览器会先等 IPv6 超时再回退 IPv4。"
} elseif ($dnsStatus -eq "RED") {
    Write-Host "  瓶颈在 DNS 解析过慢（$dnsSummary），表现为测速满速但打开网页/App 先转圈。"
} elseif ($mtuBlackhole) {
    Write-Host "  发现 MTU 黑洞（1464B 不通但 1400B 可通），常见于 PPPoE/VPN 未钳制 MSS。"
} elseif ($bgTxHigh) {
    Write-Host "  本机正在后台持续上传（$bgTxMbps Mbps），可能占满家用上行造成延迟飙升。"
} elseif ($corpWifi) {
    Write-Host "  当前处于企业或受控 Wi-Fi 环境（免给家用光猫/路由修改建议），重点排查代理分流与内网隔离。"
} elseif ($script:gwPingStatus -eq "RED") {
    Write-Host "  真凶在家里 Wi-Fi 或 Mesh 无线回程（本机到路由器这段已经高抖动/丢包）。"
} elseif ($script:pubPingStatus -eq "RED") {
    Write-Host "  局域网内段正常，瓶颈在公网出口、代理节点或后台上传占满上行。"
} elseif ($watchSpike) {
    Write-Host "  长时监控抓到间歇性 >100ms 延迟尖刺，解释了偶发游戏跳 Ping 或会议卡顿。"
} elseif ($hasProxyOrVpn) {
    Write-Host "  基础连通健康；若特定软件或 NAS 卡顿，重点排查代理是否开启全局或未绕过 192.168.0.0/16。"
} else {
    Write-Host "  电脑端基础链路健康；若偶发卡顿未抓到可加 -Watch 30 统计 P95/P99 尾延迟。"
}

Write-Host ""
Write-Host "【建议下一步】" -ForegroundColor Green
if ($linkWarn) {
    Write-Host "  1. 先做这一项：检查网线是否为 8 芯六类线并插在光猫/路由器千兆口，换线后重跑本脚本验收。"
} elseif ($wiredUnused) {
    Write-Host "  1. 先做这一项：在「网络连接 -> 属性 -> IPv4 高级」取消自动跃点并给有线网卡设较小跃点数（或临时关 Wi-Fi）。"
} elseif ($nicErrWarn) {
    Write-Host "  1. 先做这一项：重插或更换六类网线 / USB 扩展坞，重跑脚本观察 PacketErrors 是否停止增长。"
} elseif ($tcpAutoTuneDisabled) {
    Write-Host "  1. 先做这一项：以管理员运行 `netsh int tcp set global autotuninglevel=normal` 后去 https://speedtest.dayai.vip 复测单线程。"
} elseif ($ipv6Blackhole) {
    Write-Host "  1. 先做这一项：在网卡属性中临时取消勾选「Internet 协议版本 6 (TCP/IPv6)」后复测网页加载速度。"
} elseif ($dnsStatus -eq "RED") {
    Write-Host "  1. 先做这一项：将网卡 IPv4 DNS 临时设为 223.5.5.5，测试网页是否秒开。"
} elseif ($mtuBlackhole) {
    Write-Host "  1. 先做这一项：检查 VPN 客户端或路由器 PPPoE MTU（设为 1480/1492 并开启 MSS 钳制）。"
} elseif ($bgTxHigh) {
    Write-Host "  1. 先做这一项：在「任务管理器 -> 性能/进程」暂停正在高上传的网盘/同步/更新进程后复测。"
} elseif ($corpWifi) {
    Write-Host "  1. 先做这一项：保持公司无线不动，若特定服务卡顿优先核对系统代理或切换手机 5G 对比。"
} elseif ($script:gwPingStatus -eq "RED" -or $script:gwPingStatus -eq "WARN") {
    Write-Host "  1. 先做这一项：检查 Wi-Fi 是否连在 2.4GHz、靠近主路由或插网线复测一次对比。"
} elseif ($hasProxyOrVpn) {
    Write-Host "  1. 先做这一项：确认代理为绕过大陆与局域网模式（非全局），或关闭代理后复测。"
} else {
    Write-Host "  1. 先做这一项：打开 https://speedtest.dayai.vip 测一次多线程+单线程比值；抓偶发卡顿可跑 -Watch 30。"
}
Write-Host "  2. 用 AI 深度排障：把完整输出复制发给 AI；或运行下方命令安装 WiFidoctor Skill（home-network-troubleshooter），由 AI 带你逐段定位："
Write-Host "     irm https://speedtest.dayai.vip/install.ps1 | iex"
Write-Host "     (GitHub: https://github.com/bxfzzti/WiFidoctor)"
Write-Host "Privacy Notice   : Global IPv6 and public traceroute suffixes masked; no credentials collected."
