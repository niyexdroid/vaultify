# Vaultify browser extension

A read-only companion for Chrome and Edge on Windows. It searches
nothing and stores nothing: it asks the installed Vaultify app about the one
site you are on, and the app asks you to approve before it answers.

The extension holds no vault, no key and no crypto. It never reads
`vault.vfy`, never derives a key and never sees your PIN. The full reasoning
is in [EXTENSION-SECURITY.md](../EXTENSION-SECURITY.md).

## What it does

- **Fill login** — asks Vaultify for the entry matching the site's registrable
  domain, then fills the username and password into the page's login form.
- **Show two-factor code** — asks for the current six digits and the seconds
  left. The secret itself never leaves the app.
- **Copy password** and **Copy two-factor code** — Vaultify does the copying
  itself, so the value goes through the app's clipboard clearing timer exactly
  like an in-app copy. The extension is handed nothing to copy and never sees
  the value.

Each request raises an approval prompt inside Vaultify. There is no
"remember this choice" and no allowlist, by design.

## It needs the desktop app

With Vaultify not installed, the browser finds no native messaging host and
the extension says so. With Vaultify locked, it says that. With Vaultify not
running, it says that. It cannot unlock anything itself.

## Network

The extension makes no network requests. It declares no host permissions and
ships `connect-src 'none'`. Whether that CSP is enforced for every context is
not confirmed by any primary source, so the claim here is only that it does
not reach the network and carries no vault data to send — see section 6 of the
security design.

## Build and load

```
cd extension
npm install
npm test          # compiles with tsc, then runs the domain tests
```

Then load `extension/` as an unpacked extension (`chrome://extensions` or
`edge://extensions`, Developer mode, "Load unpacked"). The packaged upload is
this folder without `node_modules`, `src` and `test`.

The host side is `host/vaultify_host.dart`. The Windows installer builds it,
drops it and `vaultify_host.json` into the install folder, and points Chrome
and Edge at that manifest through `NativeMessagingHosts` registry values that
uninstalling removes — see [windows/packaging/README.md](../windows/packaging/README.md).
That manifest's `allowed_origins` must list this extension's published ID
before release; the shipped value is a loud placeholder until then.

macOS is not supported. The app sandbox blocks the bridge three separate
ways, so the Vaultify app does not answer the extension there at all — see
section 9 of the security design.
