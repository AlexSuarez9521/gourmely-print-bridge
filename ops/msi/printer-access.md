# Check the Windows service's printer access

Call `POST https://localhost.gourmelyhub.busticco.com:8181/printers/access`
only on a paired service when an operator asks for a check. Use the existing TLS listener on
127.0.0.1, verify its certificate and hostname, and use HTTP/1.1 with the
exact Host header including port 8181. Disable proxies and redirects.
Read the station's local secret into memory and send a single
`Authorization: Bearer <localSecret>` header. Never put it in a URL, command
line, transcript or file. Send no body, query string or alternate token.

A native caller omits Origin. If present, exactly one Origin must match
`https://app-gourmelyhub.busticco.com` or `https://gourmelyhub.busticco.com`.
The secret is required even with legacy local authentication disabled.
The desktop listener and alternate ports do not offer this route.

A successful check returns HTTP 200 with a result for each installed queue:

```json
{"printers":[{"name":"Example","canOpen":true,"error":null}]}
```

For a failed queue, `canOpen` is false and `error` contains the Windows
message and code, or a diagnostic if all workers remain occupied.
A missing queue in the list is not proof of access. HTTP 403 means the
request was rejected. HTTP 503 means busy or enumeration failed; HTTP 504
means enumeration timed out. No result is stored in public health.

The service allows one check at a time. Enumeration and each open/close
pair have separate two-second deadlines. A timeout (1460) stops waiting
but cannot cancel a blocked Windows call. That call keeps its worker until
it exits. At most four private workers can be occupied, separate from
printing and relay. Do not poll this route.

The service asks [OpenPrinterW](https://learn.microsoft.com/en-us/windows/win32/printdocs/openprinter)
for `PRINTER_ACCESS_USE` and then calls
[ClosePrinter](https://learn.microsoft.com/en-us/windows/win32/printdocs/closeprinter).
It submits no document or print data and makes no direct TCP probe.
Windows can cache a network queue. A successful open proves spooler access
as the service account, not live device reachability or physical output.
