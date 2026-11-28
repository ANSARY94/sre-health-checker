# Runbook: Website Health & TLS Alerts

**Trigger:** `healthcheck.ps1` exits `1` (WARNING) or `2` (CRITICAL).
**Evidence:** console table, `./out/results.csv`, `./out/results.json`.

## 1. First 2 Minutes

1. List non-OK targets:
   ```powershell
   Import-Csv ./out/results.csv | Where-Object { $_.Status -ne "OK" } | Format-Table Url, IpAddress, HttpStatus, ResponseTimeMs, CertExpiryDate, DaysUntilExpiry, Status, Reason -Wrap -AutoSize
   ```
2. Check blast radius: do failures share an IP, DNS resolver, outbound proxy/firewall, or cert issuer? Many failures at once usually means the checker's network, not the targets.
3. Re-run to separate transient from persistent: `pwsh ./healthcheck.ps1`

## 2. CRITICAL Triage (exit 2)

| Reason | Action |
| :--- | :--- |
| `Invalid URL format` | Fix the entry in `urls.txt` (must be absolute `http://` or `https://`). |
| `DNS resolution failed` / `DNS lookup timed out` / `No DNS records returned` | Check A/AAAA records, resolver reachability, domain expiry. Test with `Resolve-DnsName <host>`. |
| `Certificate expired` / `Certificate not yet valid` | Check `CertExpiryDate`; renew/rotate cert on origin, ingress or load balancer. Also check checker host clock. |
| `Certificate hostname mismatch` | Hostname must match a SAN/CN; check SNI and routing to the right backend. |
| `Certificate untrusted` | Check `CertIssuer`; look for missing intermediate CA or self-signed cert; verify checker trust store. |
| `Certificate unavailable` / `No TLS certificate presented` / `TLS inspection failed` | Confirm port 443 is open and the service speaks TLS; check firewall/WAF. |
| `HTTP 5xx` | Check upstream logs, pod/container health, CPU/memory, backend dependencies; consider recent deploys. |
| `HTTP timeout (> Ns)` / `HTTP connection failed (...)` | Check service up, ports 80/443 path, firewall, and latency vs `-TimeoutSec`. |

## 3. WARNING Triage (exit 1)

| Reason | Action |
| :--- | :--- |
| `Certificate expires in N days (<= WarnDays)` | Confirm auto-renewal is working; under 7 days is urgent. |
| `Slow response (Xms > Yms)` | Check app latency, DB/downstream calls, throttling; escalate if sustained over repeated runs. |
| `HTTP 4xx` | Confirm path, auth requirements or redirect changed intentionally; update `urls.txt` if so. |
| `No HTTPS` | Confirm plain HTTP is intentional; otherwise enforce HTTPS and install a certificate. |

## 4. Checker Errors (exit 2 with message on stderr)

* `Input file not found: <path>` : check `-InputPath` and working directory.
* `Input file is empty or contains no valid URLs` : add URLs to `urls.txt`.

## 5. Escalation & Closure

* **Platform/Network/SecOps:** DNS, TLS/CA chain, firewall, certificate renewal.
* **Application owner:** 5xx, 4xx, latency.
* **Close** after a re-run shows `Status = OK` for all affected URLs; note root cause and fix in the ticket.
