# Runbook: CRITICAL Alert for a Customer Webshop (2 a.m.)

**Scenario:** the health checker reports CRITICAL for a customer's webshop and you are on night shift. Stay calm, follow the steps in order, and write down what you see.
**Evidence:** console table, `./out/results.csv`, `./out/results.json`. Exit code `2` = CRITICAL, `1` = WARNING.

## 1. Confirm the problem (first 5 minutes)

1. Re-run the checker on only the affected URL to rule out a one-off blip:
   ```powershell
   "https://shop.example.com" | Set-Content ./one.txt; pwsh ./healthcheck.ps1 -InputPath ./one.txt
   ```
2. Read the **Reason** column. It tells you which check failed (DNS, certificate, or HTTP).
3. Confirm independently, from outside the checker:
   * Browser (ideally from your phone on mobile data): does the shop open?
   * `curl.exe -I -m 10 https://shop.example.com`
   * `Resolve-DnsName shop.example.com`
4. **Is it only this shop or many sites?** If everything fails at once, suspect the checker's own network or DNS, not the customer. Test a known-good site such as `https://www.microsoft.com`.

## 2. What to check next, in this order

| Order | Reason shown | What to check |
| :---: | :--- | :--- |
| 1 | `DNS resolution failed` / `DNS lookup timed out` / `No DNS records returned` | Domain expired? Records (A/AAAA) changed or deleted? Try another resolver: `Resolve-DnsName <host> -Server 8.8.8.8` |
| 2 | `Certificate expired` / `Certificate not yet valid` | `CertExpiryDate` and `DaysUntilExpiry` in the CSV. Did auto-renewal fail? Is the checker's clock correct? |
| 3 | `Certificate hostname mismatch` | Does the certificate cover this exact name? Wrong backend or load balancer answering? Recent change? |
| 4 | `Certificate untrusted` | `CertIssuer` in the CSV. Self-signed or missing intermediate certificate? |
| 5 | `Certificate unavailable` / `No TLS certificate presented` / `TLS inspection failed` | Is port 443 open and the service speaking TLS? Firewall or WAF change? |
| 6 | `HTTP 5xx` | The server answers but is failing. Check app and server health, recent deployments, CPU/memory, database. |
| 7 | `HTTP timeout (> Ns)` / `HTTP connection failed (...)` | Is the site reachable at all? Port 80/443, firewall, load balancer, network path. |
| 8 | `Invalid URL format` | Typo in `urls.txt`. This is a checker problem, not a customer outage. |

## 3. What you can safely fix yourself

* Re-run the checker, and correct a typo in `urls.txt` (the checker itself is yours).
* Restart the checker job if it hangs or the container is unhealthy.
* Apply a **documented** fix from the customer's own runbook, such as a standard certificate-renewal procedure, only if you are authorised and it is written down.

**Do NOT, without the owner:** change DNS records, replace certificates by hand, restart or redeploy production services, edit firewall rules, or roll back a release.

## 4. When and to whom to escalate

*(Assumed rules, adjust to your team's on-call policy.)*

| Situation | Escalate to | When |
| :--- | :--- | :--- |
| Certificate expired, hostname mismatch, untrusted | Platform / Security on-call | Immediately |
| `HTTP 5xx` or site unreachable, confirmed by your own check | Application owner / service on-call | Immediately |
| DNS failure | Network / DNS owner | Immediately |
| Not fixed or not understood after **15 minutes** | Incident lead | At 15 minutes |
| Several customers affected | Incident lead (major incident) | Immediately |
| Alert disappears on re-run and checks are healthy | Nobody | Log as transient, keep watching for 3 runs |

When you escalate, give: URL, Reason, time first seen, what you already checked.

## 5. What to tell the customer

Send a short update within 30 minutes of confirming the problem (or as your support policy requires). Do not guess the cause and do not blame anyone.

> Hello, we detected that your webshop `<URL>` is currently not available / showing a security error since `<time, timezone>`. Our team is investigating and we will update you by `<time>`. Orders may be affected during this time. We will confirm as soon as it is restored.

Send a second message when it is resolved, with the time and a one-line description of what happened.

## 6. What to record in the ticket

* URL and customer name; time the alert fired and time you confirmed it
* Checker output: Status, Reason, HTTP status, response time, certificate expiry and days left
* Your independent checks (browser, curl, DNS) and their results
* Actions you took, with times, and who you escalated to
* Customer communication sent (copy of messages)
* Resolution time and root cause (if known)

## 7. Closure

Close only after a clean re-run shows `Status = OK` for the affected URL and the customer has been told. Note follow-ups (for example a failed certificate auto-renewal) for the owning team.
