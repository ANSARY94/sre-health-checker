# SRE Website Health & TLS Certificate Checker

PowerShell 7 (`pwsh`) script that reads URLs from a text file and, for each one independently, checks DNS resolution, TLS certificate validity/expiry, and HTTP status/latency. It prints a console table, writes CSV and JSON reports, and returns an exit code (`0`, `1`, `2`) suitable for schedulers and CI.

## Project Files

| File | Purpose |
| :--- | :--- |
| `healthcheck.ps1` | The health checker script |
| `urls.txt` | Target URLs, one per line (blank lines and `#` comments ignored) |
| `out/results.csv` | CSV report (created on each run) |
| `out/results.json` | JSON report (created on each run) |
| `RUNBOOK.md` | On-call triage guide for `WARNING` / `CRITICAL` results |

## Requirements

* PowerShell 7+ (`pwsh`)
* Outbound access to DNS, TCP 80 and TCP 443

## Usage

```powershell
pwsh ./healthcheck.ps1
$LASTEXITCODE
```

Override defaults:

```powershell
pwsh ./healthcheck.ps1 -InputPath ./urls.txt -TimeoutSec 15 -WarnDays 14 -WarnLatencySec 1.5
```

## Parameters

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `-InputPath` | `./urls.txt` | Input file, one URL per line |
| `-CsvOut` | `./out/results.csv` | CSV report path (folder is created if missing) |
| `-JsonOut` | `./out/results.json` | JSON report path (folder is created if missing) |
| `-TimeoutSec` | `10` | Timeout for HTTP probes and TLS connect/handshake |
| `-WarnDays` | `30` | Valid certificate expiring within this many days = WARNING |
| `-WarnLatencySec` | `2.0` | Response time above this = WARNING |

## What Is Checked

* **DNS:** hostname resolution (fixed 5s lookup timeout); IPv4 preferred in the report.
* **TLS (https only):** SNI handshake; expiry date, days left, issuer, hostname match, chain trust. Run only if DNS resolved.
* **HTTP (http and https):** GET with up to 10 redirects; records status code and response time in ms.
* Every URL is evaluated independently; one failure never stops the run.

## Status Rules

| Status | Conditions | Example Reason text |
| :--- | :--- | :--- |
| `OK` | HTTPS, valid cert with more than `WarnDays` left, HTTP 2xx/3xx, latency within threshold | `Healthy` |
| `WARNING` | Plain `http://`, cert expiring within `WarnDays`, HTTP 4xx, or slow response | `No HTTPS`, `Certificate expires in 12 days (<= 30)`, `HTTP 404`, `Slow response (5466ms > 2000ms)` |
| `CRITICAL` | Invalid URL, DNS failure, bad certificate, connection failure/timeout, or HTTP 5xx | `Invalid URL format`, `DNS resolution failed`, `Certificate expired`, `Certificate hostname mismatch`, `Certificate untrusted`, `HTTP 503`, `HTTP timeout (> 10s)` |

Multiple reasons are joined with `; `. Overall status is the worst per-URL status.

## Exit Codes

| Code | Meaning |
| :--- | :--- |
| `0` | All URLs `OK` |
| `1` | At least one `WARNING`, no `CRITICAL` |
| `2` | At least one `CRITICAL`, **or** input file missing/empty (error printed to stderr) |

## Output Columns

`Url, Host, Scheme, IpAddress, HttpStatus, ResponseTimeMs, CertExpiryDate, DaysUntilExpiry, CertIssuer, CertValid, Status, Reason` (`N/A` where a check does not apply).

Read full reasons without console wrapping:

```powershell
Import-Csv ./out/results.csv | Select-Object Url, Status, Reason | Format-Table -Wrap -AutoSize
```

## Test Set

`urls.txt` includes healthy sites plus deliberate failures (expired, wrong-host and self-signed certs via badssl.com, a nonexistent domain, HTTP 503/404, a 5-second delay, and plain HTTP) so every status path can be demonstrated.

## Robustness Tests

```powershell
pwsh ./healthcheck.ps1 -InputPath ./missing.txt; $LASTEXITCODE   # expect 2
```

## Next Steps

Container image (`Dockerfile`, based on `mcr.microsoft.com/powershell`) and a Kubernetes `CronJob` (`cronjob.yaml`). Write reports to a writable path such as `/tmp/out` and treat exit codes `1`/`2` as alert signals, not container crashes.
