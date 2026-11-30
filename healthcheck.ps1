#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$InputPath = "./urls.txt",          # Path to the input file containing one URL per line
    [string]$CsvOut = "./out/results.csv",      # Output path for the CSV report
    [string]$JsonOut = "./out/results.json",    # Output path for the JSON report
    [int]$TimeoutSec = 10,                      # Maximum seconds to wait for HTTP/TLS connections (requirement: 10s)
    [int]$WarnDays = 30,                        # Threshold in days to flag an expiring certificate as WARNING
    [double]$WarnLatencySec = 2.0,              # Threshold in seconds to flag slow HTTP responses as WARNING
    [string]$WebhookUrl = $env:WEBHOOK_URL      # Optional: POST a JSON notification here when any result is CRITICAL
)

# Enforce strict variable/property checks and stop on unhandled script errors
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-DnsRecord {
    param(
        [Parameter(Mandatory)] [string]$HostName,
        [int]$TimeoutMs = 5000
    )

    try {
        # Perform an asynchronous DNS lookup so a stalled DNS server cannot hang the script
        $task = [System.Net.Dns]::GetHostAddressesAsync($HostName)
        if (-not $task.Wait($TimeoutMs)) {
            return [PSCustomObject]@{
                Resolved  = $false
                IpAddress = "N/A"
                Error     = "DNS lookup timed out"
            }
        }

        $addresses = $task.Result
        if (-not $addresses -or $addresses.Count -eq 0) {
            return [PSCustomObject]@{
                Resolved  = $false
                IpAddress = "N/A"
                Error     = "No DNS records returned"
            }
        }

        # Prefer IPv4 addresses for readability; fall back to IPv6 if only IPv6 records exist
        $ipv4 = @($addresses | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | ForEach-Object { $_.IPAddressToString } | Select-Object -Unique)
        $allIps = @($addresses | ForEach-Object { $_.IPAddressToString } | Select-Object -Unique)
        $chosenIps = if ($ipv4.Count -gt 0) { $ipv4 } else { $allIps }

        return [PSCustomObject]@{
            Resolved  = $true
            IpAddress = ($chosenIps -join ", ")
            Error     = $null
        }
    }
    catch {
        # Catch NXDOMAIN / non-existent domain exceptions (e.g., nonexistent.invalid)
        return [PSCustomObject]@{
            Resolved  = $false
            IpAddress = "N/A"
            Error     = "DNS resolution failed"
        }
    }
}

function Invoke-HttpProbe {
    param(
        [Parameter(Mandatory)] [Uri]$Uri,
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )

    # Configure HttpClient to follow HTTP redirects (301/302/etc.) up to 10 hops
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $true
    $handler.MaxAutomaticRedirections = 10

    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd("JuniorSRE-HealthChecker/1.0")

    # Measure total round-trip response time (including redirects) using a high-resolution Stopwatch
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $response = $client.GetAsync($Uri).GetAwaiter().GetResult()
        $sw.Stop()

        $statusCode = [int]$response.StatusCode
        $response.Dispose()

        return [PSCustomObject]@{
            Connected      = $true
            TimedOut       = $false
            HttpStatus     = $statusCode
            ResponseTimeMs = [int][Math]::Round($sw.Elapsed.TotalMilliseconds)
            Error          = $null
        }
    }
    catch [System.Threading.Tasks.TaskCanceledException] {
        # HttpClient throws TaskCanceledException when the request exceeds $TimeoutSeconds
        $sw.Stop()
        return [PSCustomObject]@{
            Connected      = $false
            TimedOut       = $true
            HttpStatus     = $null
            ResponseTimeMs = [int][Math]::Round($sw.Elapsed.TotalMilliseconds)
            Error          = "HTTP timeout (> ${TimeoutSeconds}s)"
        }
    }
    catch {
        # Catch connection refusals, resets, or TLS handshake failures during the HTTP request
        $sw.Stop()
        $msg = $_.Exception.InnerException.Message
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = $_.Exception.Message }

        return [PSCustomObject]@{
            Connected      = $false
            TimedOut       = $false
            HttpStatus     = $null
            ResponseTimeMs = [int][Math]::Round($sw.Elapsed.TotalMilliseconds)
            Error          = "HTTP connection failed ($msg)"
        }
    }
    finally {
        # Always release sockets and unmanaged HTTP resources
        $client.Dispose()
        $handler.Dispose()
    }
}

function Get-TlsCertificateInfo {
    param(
        [Parameter(Mandatory)] [string]$HostName,
        [int]$Port = 443,
        [int]$TimeoutMs = 5000
    )

    # Thread-safe hashtable to capture TLS validation errors inside the SslStream callback
    $validationState = [hashtable]::Synchronized(@{
        PolicyErrors = [System.Net.Security.SslPolicyErrors]::None
        ChainErrors  = @()
    })

    # Record validation errors and return $true so the handshake still completes for inspection
    $callback = [System.Net.Security.RemoteCertificateValidationCallback]{
        param($sender, $certificate, $chain, $sslPolicyErrors)
        $validationState.PolicyErrors = $sslPolicyErrors
        if ($chain -and $chain.ChainStatus) {
            $validationState.ChainErrors = @(
                $chain.ChainStatus |
                Where-Object { $_.Status -ne [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::NoError } |
                ForEach-Object { $_.Status.ToString() }
            )
        }
        return $true
    }

    $tcpClient = [System.Net.Sockets.TcpClient]::new()
    $tcpClient.ReceiveTimeout = $TimeoutMs
    $tcpClient.SendTimeout = $TimeoutMs
    $sslStream = $null

    try {
        # 1. Open TCP connection to target host and port
        $connectTask = $tcpClient.ConnectAsync($HostName, $Port)
        if (-not $connectTask.Wait($TimeoutMs)) {
            throw "TCP connect timed out after $TimeoutMs ms"
        }
        # 2. Authenticate TLS client stream with SNI ($HostName)
        $sslStream = [System.Net.Security.SslStream]::new($tcpClient.GetStream(), $false, $callback)
        $sslStream.AuthenticateAsClient($HostName)

        if (-not $sslStream.RemoteCertificate) {
            return [PSCustomObject]@{
                Available       = $false
                ExpiryDate      = "N/A"
                DaysUntilExpiry = $null
                Issuer          = "N/A"
                IsValid         = $false
                IssueDetail     = "No TLS certificate presented"
            }
        }

        # 3. Read certificate expiration and issuer in UTC
        $cert2 = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($sslStream.RemoteCertificate)
        $nowUtc = (Get-Date).ToUniversalTime()
        $notAfterUtc = $cert2.NotAfter.ToUniversalTime()
        $notBeforeUtc = $cert2.NotBefore.ToUniversalTime()
        $daysLeft = [int][Math]::Floor(($notAfterUtc - $nowUtc).TotalDays)

        $issues = [System.Collections.Generic.List[string]]::new()
        $policyErrors = $validationState.PolicyErrors

        if ($nowUtc -gt $notAfterUtc) {
            $issues.Add("Certificate expired")
        }
        elseif ($nowUtc -lt $notBeforeUtc) {
            $issues.Add("Certificate not yet valid")
        }

        if (($policyErrors -band [System.Net.Security.SslPolicyErrors]::RemoteCertificateNameMismatch) -ne 0) {
            $issues.Add("Certificate hostname mismatch")
        }

        if (($policyErrors -band [System.Net.Security.SslPolicyErrors]::RemoteCertificateChainErrors) -ne 0) {
            $nonTimeChainErrors = @($validationState.ChainErrors | Where-Object { $_ -ne "NotTimeValid" })
            if ($nonTimeChainErrors.Count -gt 0 -or $issues.Count -eq 0) {
                $issues.Add("Certificate untrusted")
            }
        }

        if (($policyErrors -band [System.Net.Security.SslPolicyErrors]::RemoteCertificateNotAvailable) -ne 0) {
            $issues.Add("Certificate unavailable")
        }

        $isValid = ($issues.Count -eq 0) -and ($policyErrors -eq [System.Net.Security.SslPolicyErrors]::None)

        return [PSCustomObject]@{
            Available       = $true
            ExpiryDate      = $notAfterUtc.ToString("yyyy-MM-dd")
            DaysUntilExpiry = $daysLeft
            Issuer          = $cert2.Issuer
            IsValid         = $isValid
            IssueDetail     = if ($issues.Count -gt 0) { ($issues -join ", ") } else { $null }
        }
    }
    catch {
        return [PSCustomObject]@{
            Available       = $false
            ExpiryDate      = "N/A"
            DaysUntilExpiry = $null
            Issuer          = "N/A"
            IsValid         = $false
            IssueDetail     = "TLS inspection failed: $($_.Exception.Message)"
        }
    }
    finally {
        if ($sslStream) { $sslStream.Dispose() }
        $tcpClient.Dispose()
    }
}

# --- Step 1: Validate input file existence and non-empty content ---
if (-not (Test-Path -LiteralPath $InputPath -PathType Leaf)) {
    [Console]::Error.WriteLine("Input file not found: $InputPath")
    exit 2
}

# Read file, trim whitespace, and ignore blank lines or '#' comment lines
$rawLines = Get-Content -LiteralPath $InputPath -Encoding UTF8
$urls = @(
    $rawLines |
    ForEach-Object { $_.Trim() } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not $_.StartsWith("#") }
)

if ($urls.Count -eq 0) {
    [Console]::Error.WriteLine("Input file is empty or contains no valid URLs: $InputPath")
    exit 2
}

$results = [System.Collections.Generic.List[object]]::new()

# --- Step 2: Evaluate each URL independently (one failure never stops the loop) ---
foreach ($rawUrl in $urls) {
    $parsedUri = $null
    $isValidUri = [Uri]::TryCreate($rawUrl, [UriKind]::Absolute, [ref]$parsedUri) -and ($parsedUri.Scheme -in @("http", "https"))

    # Guard against malformed URLs in the input file
    if (-not $isValidUri) {
        $results.Add([PSCustomObject]@{
            Url             = $rawUrl
            Host            = "N/A"
            Scheme          = "N/A"
            IpAddress       = "N/A"
            HttpStatus      = "N/A"
            ResponseTimeMs  = "N/A"
            CertExpiryDate  = "N/A"
            DaysUntilExpiry = "N/A"
            CertIssuer      = "N/A"
            CertValid       = "N/A"
            Status          = "CRITICAL"
            Reason          = "Invalid URL format"
        })
        continue
    }

    $criticalReasons = [System.Collections.Generic.List[string]]::new()
    $warningReasons  = [System.Collections.Generic.List[string]]::new()

    $hostName = $parsedUri.Host
    $scheme   = $parsedUri.Scheme.ToLowerInvariant()
    $port     = if ($parsedUri.IsDefaultPort) { if ($scheme -eq "https") { 443 } else { 80 } } else { $parsedUri.Port }

    # Check A: DNS resolution
    $dns = Resolve-DnsRecord -HostName $hostName
    if (-not $dns.Resolved) {
        $criticalReasons.Add($dns.Error)
    }

    # Check B: TLS Certificate & Check C: HTTP Probe (only run if DNS succeeded)
    $http = $null
    $cert = $null

    if ($dns.Resolved) {
        if ($scheme -eq "https") {
            # Run TLS inspection first so broken certs report exact cert details instead of generic HTTP errors
            $cert = Get-TlsCertificateInfo -HostName $hostName -Port $port -TimeoutMs ($TimeoutSec * 1000)
            if (-not $cert.IsValid) {
                $criticalReasons.Add($cert.IssueDetail)
            }
            elseif ($null -ne $cert.DaysUntilExpiry -and $cert.DaysUntilExpiry -le $WarnDays) {
                $warningReasons.Add("Certificate expires in $($cert.DaysUntilExpiry) days (<= $WarnDays)")
            }
        }
        else {
            # Plain HTTP URLs trigger WARNING per status rules ("the site has no HTTPS")
            $warningReasons.Add("No HTTPS")
        }

        $http = Invoke-HttpProbe -Uri $parsedUri -TimeoutSeconds $TimeoutSec

        if (-not $http.Connected) {
            # Avoid duplicate "HTTP connection failed" noise when HttpClient only failed due to an already-detected invalid cert
            if (-not ($scheme -eq "https" -and $cert -and -not $cert.IsValid)) {
                $criticalReasons.Add($http.Error)
            }
        }
        else {
            # Evaluate HTTP status codes (5xx -> CRITICAL, 4xx -> WARNING)
            if ($http.HttpStatus -ge 500 -and $http.HttpStatus -le 599) {
                $criticalReasons.Add("HTTP $($http.HttpStatus)")
            }
            elseif ($http.HttpStatus -ge 400 -and $http.HttpStatus -le 499) {
                $warningReasons.Add("HTTP $($http.HttpStatus)")
            }

            # Evaluate response latency (> 2 seconds -> WARNING)
            $warnLatencyMs = [int]($WarnLatencySec * 1000)
            if ($http.ResponseTimeMs -gt $warnLatencyMs) {
                $warningReasons.Add("Slow response ($($http.ResponseTimeMs)ms > ${warnLatencyMs}ms)")
            }
        }
    }

    # Combine reasons with CRITICAL taking precedence over WARNING
    $status = "OK"
    $allReasons = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $criticalReasons) { $allReasons.Add($r) }
    foreach ($r in $warningReasons)  { $allReasons.Add($r) }

    if ($criticalReasons.Count -gt 0) {
        $status = "CRITICAL"
    }
    elseif ($warningReasons.Count -gt 0) {
        $status = "WARNING"
    }

    $reasonText = if ($allReasons.Count -gt 0) { $allReasons -join "; " } else { "Healthy" }

    # Append unified result object used for console, CSV, and JSON outputs
    $results.Add([PSCustomObject]@{
        Url             = $rawUrl
        Host            = $hostName
        Scheme          = $scheme
        IpAddress       = $dns.IpAddress
        HttpStatus      = if ($http -and $null -ne $http.HttpStatus) { $http.HttpStatus } else { "N/A" }
        ResponseTimeMs  = if ($http -and $http.Connected) { $http.ResponseTimeMs } else { "N/A" }
        CertExpiryDate  = if ($scheme -eq "https" -and $cert) { $cert.ExpiryDate } else { "N/A" }
        DaysUntilExpiry = if ($scheme -eq "https" -and $cert -and $null -ne $cert.DaysUntilExpiry) { $cert.DaysUntilExpiry } else { "N/A" }
        CertIssuer      = if ($scheme -eq "https" -and $cert) { $cert.Issuer } else { "N/A" }
        CertValid       = if ($scheme -eq "https" -and $cert) { $cert.IsValid } else { "N/A" }
        Status          = $status
        Reason          = $reasonText
    })
}

# --- Step 3: Print readable console table with required columns ---
$results |
    Select-Object `
        @{Name = "URL"; Expression = { $_.Url } },
        @{Name = "IP"; Expression = { ($_.IpAddress -split ", ")[0] } },
        @{Name = "HTTP"; Expression = { $_.HttpStatus } },
        @{Name = "Time(ms)"; Expression = { $_.ResponseTimeMs } },
        @{Name = "CertExpiry"; Expression = { $_.CertExpiryDate } },
        @{Name = "DaysLeft"; Expression = { $_.DaysUntilExpiry } },
        @{Name = "Status"; Expression = { $_.Status } },
        @{Name = "Reason"; Expression = { $_.Reason } } |
    Format-Table -AutoSize -Wrap

# --- Step 4a: Ensure output directories exist and save both CSV and JSON ---
foreach ($outPath in @($CsvOut, $JsonOut)) {
    $parentDir = Split-Path -Path $outPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }
}

$results | Export-Csv -LiteralPath $CsvOut -Encoding UTF8
$results | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $JsonOut -Encoding UTF8

Write-Host "Saved CSV report to:  $CsvOut"
Write-Host "Saved JSON report to: $JsonOut"
# --- Step 4b: Optional webhook notification (only when at least one result is CRITICAL) ---
$criticalResults = @($results | Where-Object { $_.Status -eq "CRITICAL" })

if ($criticalResults.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($WebhookUrl)) {
    $webhookUri = $null
    $webhookOk = [Uri]::TryCreate($WebhookUrl, [UriKind]::Absolute, [ref]$webhookUri) -and ($webhookUri.Scheme -in @("http", "https"))

    if (-not $webhookOk) {
        [Console]::Error.WriteLine("Webhook URL is not a valid http/https URL; notification skipped.")
    }
    else {
        try {
            $payload = [ordered]@{
                text      = "Health check: $($criticalResults.Count) of $($results.Count) URL(s) CRITICAL"
                timestamp = (Get-Date).ToUniversalTime().ToString("o")
                host      = [Environment]::MachineName
                critical  = @($criticalResults | ForEach-Object { [ordered]@{ url = $_.Url; reason = $_.Reason } })
            } | ConvertTo-Json -Depth 4

            Invoke-RestMethod -Uri $webhookUri -Method Post -Body $payload -ContentType "application/json" -TimeoutSec $TimeoutSec | Out-Null
            Write-Host "Webhook notification sent ($($criticalResults.Count) CRITICAL)."
        }
        catch {
            # A failed notification must never change the report or the exit code
            [Console]::Error.WriteLine("Webhook notification failed: $($_.Exception.Message)")
        }
    }
}

# --- Step 5: Exit with status-based exit code (0 = all OK, 1 = worst is WARNING, 2 = any CRITICAL) ---
if ($results | Where-Object { $_.Status -eq "CRITICAL" }) {
    exit 2
}
elseif ($results | Where-Object { $_.Status -eq "WARNING" }) {
    exit 1
}
else {
    exit 0
}

