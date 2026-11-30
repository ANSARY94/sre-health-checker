# SRE Website Health & TLS Certificate Checker

A small PowerShell 7 (`pwsh`) tool that reads URLs from a text file and, for each URL independently, checks **DNS**, **HTTP** and the **TLS certificate**. It prints a console table, saves CSV and JSON reports, and returns an exit code (`0`, `1`, `2`) so a scheduler can alert on it. A one-page on-call guide is in [RUNBOOK.md](RUNBOOK.md).

## Project Files

| File | Purpose |
| :--- | :--- |
| `healthcheck.ps1` | The checker script |
| `urls.txt` | The 10 test URLs (blank lines and `#` comments are ignored) |
| `RUNBOOK.md` | One-page 2 a.m. on-call runbook |
| `Dockerfile` | Packages the checker in a PowerShell 7 container |
| `cronjob.yaml` | Kubernetes CronJob that runs the container every 15 minutes |
| `examples/` | Sample output: `results.csv`, `results.json`, `console-output.png` |

## Requirements

* PowerShell 7+ (`pwsh`). Tested on Windows. Nothing else to install.
* Outbound access to DNS, TCP 80 and TCP 443.
* No cloud account or paid service.

## How to Run

```powershell
pwsh ./healthcheck.ps1
$LASTEXITCODE
```

Override defaults:

```powershell
pwsh ./healthcheck.ps1 -InputPath ./urls.txt -TimeoutSec 15 -WarnDays 14 -WarnLatencySec 1.5
```

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `-InputPath` | `./urls.txt` | Input file, one URL per line |
| `-CsvOut` | `./out/results.csv` | CSV report path (folder is created if missing) |
| `-JsonOut` | `./out/results.json` | JSON report path (folder is created if missing) |
| `-TimeoutSec` | `10` | Timeout for the HTTP request and the TLS connect/handshake |
| `-WarnDays` | `30` | A valid certificate expiring within this many days = WARNING |
| `-WarnLatencySec` | `2.0` | Response time above this = WARNING |
| `-WebhookUrl` | *(empty)* or env var `WEBHOOK_URL` | Optional. When set, a JSON `POST` is sent if at least one result is `CRITICAL` |

## What Is Checked

1. **DNS:** does the hostname resolve, and to which IP(s)? (fixed 5 s lookup timeout; IPv4 shown first)
2. **TLS (https only):** expiry date, days until expiry, issuer, hostname match and chain trust. Runs only if DNS resolved.
3. **HTTP (http and https):** GET request, redirects followed (max 10), final status code and total response time, with the 10 s timeout.

## Status Rules

| Status | When | Example Reason |
| :--- | :--- | :--- |
| `CRITICAL` | Invalid URL, DNS failure, no connection or timeout, HTTP 5xx, certificate expired / not yet valid / untrusted / hostname mismatch | `DNS resolution failed`, `Certificate expired`, `HTTP 503` |
| `WARNING` | Certificate expires within 30 days, response slower than 2 s, HTTP 4xx, no HTTPS | `Certificate expires in 12 days (<= 30)`, `Slow response (5466ms > 2000ms)`, `HTTP 404`, `No HTTPS` |
| `OK` | None of the above | `Healthy` |

If a URL has several problems, all reasons are listed (separated by `; `) and the worst status wins.

## Exit Codes

| Code | Meaning |
| :--- | :--- |
| `0` | All URLs are `OK` |
| `1` | Worst result is `WARNING` |
| `2` | Any result is `CRITICAL`, **or** the input file is missing/empty (a clear message is printed to stderr, no crash) |

## Webhook Notification (optional)

If `-WebhookUrl` (or the `WEBHOOK_URL` environment variable) is set and at least one URL is `CRITICAL`, the script sends one JSON `POST` after the reports are saved:

```powershell
pwsh ./healthcheck.ps1 -WebhookUrl "https://webhook.site/<your-unique-id>"
```

```json
{
  "text": "Health check: 5 of 10 URL(s) CRITICAL",
  "timestamp": "2026-11-30T12:00:00.0000000Z",
  "host": "MY-PC",
  "critical": [ { "url": "https://expired.badssl.com", "reason": "Certificate expired" } ]
}
```

`WARNING` results do not notify. A failed notification is written to stderr and never changes the reports or the exit code. Treat the webhook URL as a secret: do not commit it. In Kubernetes it should be supplied from a Secret as the `WEBHOOK_URL` environment variable (not configured in `cronjob.yaml` yet).

## Output

Console table columns: URL, IP, HTTP, Time(ms), CertExpiry, DaysLeft, Status, Reason. The console shows only the first IP per host to keep the table readable; the reports keep all IPs. The same data (plus Host, Scheme, CertIssuer, CertValid) is saved to CSV and JSON. `N/A` means the check did not apply or could not run.

The console table can wrap the Reason column on narrow windows. To read full reasons:

```powershell
Import-Csv ./out/results.csv | Select-Object Url, Status, Reason | Format-Table -Wrap -AutoSize
```

![Console output](examples/console-output.png)

## Sample Results (10 test URLs)

| URL | Status | Reason | Why |
| :--- | :--- | :--- | :--- |
| www.microsoft.com, github.com | OK | Healthy | Valid cert, HTTP 200, fast |
| expired.badssl.com | CRITICAL | Certificate expired | Cert expired in 2015, reported with its real dates |
| wrong.host.badssl.com | CRITICAL | Certificate hostname mismatch | Cert is for a different name |
| self-signed.badssl.com | CRITICAL | Certificate untrusted | Not issued by a trusted CA |
| nonexistent.invalid | CRITICAL | DNS resolution failed | `.invalid` never resolves |
| httpbin.org/status/503 | CRITICAL | HTTP 503 | Server error |
| httpbin.org/status/404 | WARNING | HTTP 404 | Client error |
| httpbin.org/delay/5 | WARNING | Slow response (~5.4 s > 2 s) | Deliberate 5 s delay, still under the 10 s timeout |
| httpforever.com | WARNING | No HTTPS | Plain HTTP only |

Overall exit code for this list: `2`.

## Design Decisions

* **.NET classes instead of `Invoke-WebRequest`:** `HttpClient` gives precise control over the timeout, redirects and response time. `SslStream` lets me read the certificate even when it is invalid.
* **Certificate inspected separately from HTTP:** the TLS validation callback records the errors and then accepts the certificate, so expiry, days left and issuer are still reported for broken certificates (a task requirement). The HTTP request itself keeps strict validation.
* **No duplicate reasons:** when the certificate is bad, the HTTP request also fails; only the certificate reason is shown because it is the real cause.
* **Per-URL isolation:** every URL is wrapped in its own error handling, so one failure never stops the run.
* **Plain data objects:** one result object per URL feeds the table, the CSV, the JSON and the exit code, so all outputs always agree.
* **Simple and sequential:** easy to read and explain; speed is not critical for 10 URLs.
* **TCP connect timeout:** `TcpClient.Connect()` has no timeout of its own, so the TLS check uses `ConnectAsync` with the same `-TimeoutSec` limit. An unreachable host can no longer stall the run.
* **Webhook is optional and non-blocking:** notifications run after the reports are written, only for `CRITICAL`, and a failed send is logged but never changes the exit code.

## Assumptions and Decisions for Cases the Rules Do Not Cover

* **Invalid URL in the file** (not absolute `http`/`https`): `CRITICAL`, `Invalid URL format`.
* **Certificate not yet valid, or no certificate presented:** `CRITICAL`.
* **HTTP 3xx:** redirects are followed, so the final status decides. A 2xx/3xx final status is healthy.
* **HTTP 1xx or other unusual codes:** treated as healthy (not expected in practice).
* **Plain `http://` URLs:** no certificate check; `WARNING` with `No HTTPS` (still `CRITICAL` if the HTTP request fails or returns 5xx).
* **DNS failure:** HTTP and TLS checks are skipped because they cannot succeed.
* **Slow responses:** the latency warning applies only when the request completes. A request above the timeout is `CRITICAL` (`HTTP timeout`).
* **Exactly 30 days left:** `WARNING` (the rule is "within 30 days", implemented as `<= 30`).
* **Thresholds:** 10 s timeout, 30 days and 2 s are defaults, adjustable by parameters.

## Known Limitations

* URLs are checked one after another (no parallelism), so a long list with many timeouts takes a while.
* The certificate is checked for the **original hostname only**, not for any redirect target on another domain.
* The TLS check and the HTTP request use two separate connections, and the reported IP comes from a separate DNS lookup, so with load balancers they may hit different servers.
* Only a `GET` on the given URL is performed (no content checks, no authentication, no proxy settings).
* Response time includes redirects and connection setup, not only server processing time.
* The DNS timeout (5 s) is fixed, not a parameter.
* The public test hosts (for example `badssl.com`) occasionally accept connections slowly or not at all; the TLS check then reports `TLS inspection failed: TCP connect timed out`. Re-running the script normally clears it.
* Notifications go to a single webhook and only for `CRITICAL` results. There is no retry, and a failed send is only logged to stderr.

## Observations on the Public Test Sites

These sites are not under our control. In my runs all ten URLs behaved as described above. If a site looks wrong (for example `httpbin.org` slow, unavailable or returning a 5xx by itself), I would:

1. Re-run the script to see whether it is transient.
2. Confirm with an independent tool, for example `curl.exe -I -m 10 https://httpbin.org/status/503`, or open the URL in a browser.
3. Compare with `Resolve-DnsName <host>` for DNS problems.

Response times and IP addresses will vary between runs and locations. Certificate days left decrease daily.

## Docker (optional)

```powershell
docker build -t sre-health-checker:1.0 .
docker run --rm sre-health-checker:1.0; $LASTEXITCODE
```

The image uses `mcr.microsoft.com/powershell`, runs as a non-root user, and writes reports to `/tmp/out`. An exit code of `1` or `2` is the alert signal, not a crash.
Rebuild the image after changing `healthcheck.ps1` so it includes the latest script.

## Kubernetes CronJob (optional)

`cronjob.yaml` runs the container every 15 minutes with `concurrencyPolicy: Forbid`, `restartPolicy: Never` and `backoffLimit: 0`, so a run that exits `1` or `2` is shown as a **Failed** Job (visible with `kubectl get jobs`) and is not retried. Reports live in an `emptyDir` at `/tmp/out` and disappear with the pod; read the console table with `kubectl logs`.

```powershell
kubectl apply --dry-run=client -f cronjob.yaml          # validate the manifest
kubectl apply -f cronjob.yaml                           # deploy
kubectl create job --from=cronjob/sre-health-checker manual-test-1   # run now
kubectl logs job/manual-test-1
```

With kind or minikube, load the image first (`kind load docker-image sre-health-checker:1.0` or `minikube image load sre-health-checker:1.0`).
