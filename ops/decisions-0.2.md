# Decisions around 0.2

Prices and rules read on 30 December 2026.

## Windows signing for new shops

Without a signature, a downloaded installer shows the blue «Windows protegió su
PC» screen, and the permission question says «Editor desconocido». Copying the
installer through a remote session avoids the blue screen, so Pizza Brava does
not need this. Since 2024 no certificate removes the blue screen on the first
day; reputation grows with each signed version ([Microsoft, updated 10 Nov
2026](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/code-signing-options)).

| Option | Price | For us |
|---|---|---|
| [SignPath Foundation](https://signpath.org/terms) | free | Open source with an OSI licence, built in CI, approved per version. The publisher shown is «SignPath Foundation». They have to accept the project. |
| [Certum Open Source](https://shop.certum.eu/open-source-code-signing.html) | €69 for the set with card and reader | Issued to a person: «Open Source Developer» plus the name. The card does not fit in CI. Resellers describe it as non-commercial; ask first. |
| [SSL.com OV](https://www.ssl.com/products/software-integrity/code-signing/ov/) with [cloud signing](https://www.ssl.com/products/software-integrity/signing-service/) | $129 a year plus $15 a month: about $309 the first year | The company's name. Works from CI. |
| Other OV certificates | $150 to $300 a year, according to Microsoft | The company's name. |
| Azure Artifact Signing | about $9.99 a month | Not for us: organizations in USA, Canada, EU and UK only. |
| EV certificate | $400 or more a year | No advantage for this screen since 2024. |

**Recommendation:** ask SignPath Foundation now, it costs nothing. If they say
no, or if the owner wants to see «GourmelyHub» in the question, SSL.com OV with
cloud signing. Only needed before new shops install by themselves.

## Printing without a certificate

**With internet, printing already works without it.** Kitchen tickets go from the
server to the service. For receipts, pre-bills and Z reports the web looks for
the local program first and, when it does not answer, asks the server
(`apps/platform-web/lib/receipt-printer.ts`). The one condition is that **every
printer has its station assigned**; without a station a USB printer is not
reachable from the server.

What dies with the certificate is printing **without internet** from the same
computer (`offline-comanda-print.ts` and `printOfflineReceipt`) and the list of
printers of that computer in the settings screen.

- **For now:** the engine update brings the new certificate. One approval every
  renewal, no visit. The lifetime of public certificates keeps getting shorter,
  and the private half of this one is public in the repository, so the authority
  can revoke it on request. This path is good for months, not for ever.
- **Next:** a web page may talk to `http://` or `ws://127.0.0.1`. Chrome asks the
  person once for permission to reach this computer
  ([Chrome](https://developer.chrome.com/docs/modern-web-guidance/guides/security/local-network-access)).
  The bridge would add that local address and prove who it is with a key shared
  through the server. The web would change in three places: a button «Vincular
  este navegador», signing each message with that key, and trying the new
  address before the old one. The design is written; it arrives as an engine
  update, without a visit.

## Can the service install a new installer by itself?

**Not in 0.2.0.** The service runs with the least permission that prints. To
install a package something on that computer has to run as SYSTEM on orders from
the network. Then a stolen signing key, or a mistake in one script, would give
complete control of every till instead of a bad print engine.

What stays out of reach of an automatic update is small: the supervisor, the
registration of the service, the trusted key and the windows of the Start menu.

The door is open. `setup.ps1` already runs as SYSTEM, without a person, survives
a power cut and goes back alone; a later MSI over 0.2.0 with its return is proved
in the lab. A future version needs one more piece: a SYSTEM task that accepts
only a package signed with a **second key kept offline**, in the quiet hours.
Until then a new supervisor takes one remote session, not a trip.

## Findings of the validation of `556c61f`, and what was left

Fixed: B1, B2, I1, I3, I5 to I12 and I14. I2 and I4 need the owner's steps in
[publishing.md](publishing.md); the workflows already refuse without them (I4)
or forget the token before running other people's code (I2).

| Left | Why |
|---|---|
| I13: if the engine cannot start at boot, Windows tries every 5 seconds | It does come back, and the disk stays bounded. Only the Windows event list gets long. |
| I15: actions named by version and not by commit | None of them runs in a job that has the signing key, except GitHub's own. The rest of I15 is fixed. |
