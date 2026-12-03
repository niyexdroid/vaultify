# Extension security design (milestone 12)

Settled 2026-12-01. This document answers the open questions SPEC.md
milestone 12 requires to be settled before any extension code is written.
Where a question could not be answered from a primary source, that is said
plainly and the design is built so the answer does not matter.

The shape being secured: a Manifest V3 extension talks to a small native
messaging host (`vaultify_host.exe`, built with `dart compile exe`); the host
talks to the running Flutter app over a local channel; the app is the only
process that unlocks the vault. The extension gets one entry at a time and
never the vault.

## 1. Trust model

Trusted: the Flutter app, and the operating system user account it runs as.

Not trusted: the extension, the host process, and every other process running
as the same user. Native messaging gives no cryptographic identity, a local
pipe or socket can be opened by any local process, and store updates ship
silently. So the design assumes the extension and the host can be replaced by
something hostile at any time, and limits what that buys the attacker to
"one entry the user visibly approved".

Out of scope, as for the rest of Vaultify: malware running as the user with a
keylogger or debugger attached to the app. Nothing in a desktop password
manager survives that, and pretending otherwise would shape the design wrongly.

## 2. How the host authenticates to the app

**Amended 2026-12-01, during implementation.** The first draft of this section
specified a Windows named pipe with a user-only DACL, plus a peer process-id
and executable-path check. Dart cannot do either: `dart:io` has no named pipe
server API and no way to read a peer's process id, and Dart's unix domain
socket support does not cover Windows. Building them would mean FFI wrappers
around `CreateNamedPipe` and `GetNamedPipeClientProcessId` on Windows and a
separate path on macOS — a large amount of new native code in the one place
where a bug is most expensive. The channel below is what is actually built.

The channel is a TCP listener on `127.0.0.1` with an ephemeral port, created by
the app only while the vault is unlocked and closed on lock. The app writes a
handshake file next to its own data — `%LOCALAPPDATA%\Vaultify\bridge.json` on
Windows, `~/Library/Application Support/Vaultify/bridge.json` on macOS —
holding that port and a freshly generated random token, and deletes the file on
lock. The host reads the file, connects, and sends the token with every
request; the app compares it in constant time and drops a connection that gets
it wrong.

What this gives up, stated plainly: loopback TCP can be connected to by any
process running on the machine, and the token file can be read by any process
running as this user, so the token proves "something that could read this
user's own app data" and nothing more. The named pipe design would have proved
the same thing — a local attacker as the same user can replace the host binary
or inject into it either way, which is why the first draft already called peer
identity weak. The protections that remain are real but modest: another *user*
cannot read the file on a default Windows or macOS profile; the port is
ephemeral, so it is not guessable from outside; the listener exists only while
the vault is unlocked; and the token changes on every unlock.

Treat the token as a spam filter, not an authenticator. The gate that matters
is the approval prompt in section 4.

Because peer identity cannot be trusted, the real gate is the third one: the
app asks the user. See section 4. Authentication decides *which process may
speak*; approval decides *what it may have*. The security of the feature rests
on approval, not on authentication.

Rate limit: the app accepts at most one connection at a time and at most ten
requests a minute, then stops answering for a minute. This keeps a hostile host
from grinding through entry names.

## 3. Matching an entry to a site, without browsing history

Nothing about the user's browsing is ever stored, by the extension, the host or
the app. No history, no visit counts, no "last used on" field. Requests are
answered and forgotten; the host keeps no log and no cache, and the app records
nothing to disk about them.

What the extension sends is the registrable domain of the page's origin only
(`login.example.co.uk` reduced to `example.co.uk`), never the full URL, never a
path or query string. The Public Suffix List rules for this are embedded in the
extension at build time rather than fetched, since the app takes no network
access.

`Entry` today has `name`, `username`, `password` and an optional TOTP secret;
it has no site field, and this milestone does not add one. Matching is done in
the app, over the decrypted entry names already in memory: an entry matches
when its name, lowercased and stripped of spaces, equals the registrable domain
or equals the domain's first label (so an entry named "GitHub" matches
`github.com`). Nothing fuzzier. If a later milestone adds an explicit site
field to the vault format, it supersedes this rule; until then, no file format
change and no migration.

Look-alike domains. The app matches on the registrable domain it was handed, so
`githab.com` simply finds no entry named `githab` and the answer is "no match" —
the attack does not get a GitHub password by asking for one. The remaining risk
is the user themselves saving an entry named after the look-alike domain, which
no local check can detect. Two things reduce the damage: the approval prompt
shows the exact domain that asked, in full, beside the entry name it would
release, so a wrong domain is visible at the moment of approval; and a
punycode/IDN domain is shown in its `xn--` form as well as its display form, so
a homograph cannot hide inside the prompt.

## 4. Approval: unlocked is not enough

Filling an entry always needs an explicit in-app approval, not merely an
unlocked vault. The app raises a prompt naming the asking domain and the entry,
and releases nothing until the user confirms. There is no "remember this
choice", no allowlist and no silent path, because every one of those turns a
compromised extension back into a vault dump: an extension that can ask
silently can ask three thousand times.

Searching is held to the same rule. The extension never receives a list of
entry names. It asks about one domain and learns only whether the user approved
an answer for it. "Search the vault" in the extension UI therefore means
"ask about the site you are on", which is all the autofill case needs.

What a single approval releases: the username, the password, and — if asked for
separately and approved separately — the current TOTP code. Never the TOTP
secret itself, only the six digits for the current window, so a hostile
extension cannot walk off with the ability to generate future codes. Never the
entry id, the created/updated dates, or any other entry.

Clipboard copies initiated from the extension are performed by the app, not by
the extension, so they go through the existing `ClipboardGuard` and
`sensitive_clipboard` paths and clear on the same timer as an in-app copy. The
extension is handed nothing to copy.

## 5. When the app is locked or not running

The host never unlocks anything and never prompts for the PIN. It has no crypto
at all: because the app answers every request from entries it has already
decrypted in memory, the host never touches `vault.vfy` and does not link
`lib/core/crypto/`. SPEC.md's "no duplicated crypto" paragraph is therefore
moot rather than satisfied — there is no second copy because there is no copy.
The host does import `lib/core/extension/bridge_protocol.dart` from the same
package, which is only the wire format.

- App unlocked: request proceeds to the approval prompt.
- App running but locked: the app refuses and returns `locked`. The extension
  shows "Vaultify is locked — unlock it to continue" and nothing else. It does
  not and cannot offer to unlock.
- App not running: the channel does not exist, the connect fails, and the host
  returns `unavailable`. The extension shows "Vaultify is not running". The
  host does not launch the app; auto-launching a GUI app from a browser-spawned
  child process is exactly the behaviour the console-subsystem host exists to
  avoid, and it would also let a web page cause a window to appear.
- Vaultify not installed: the native messaging manifest is absent, the browser
  cannot find a host, and the extension says so. This is accepted.

A refusal is the same shape of answer whether an entry exists, matches, or was
declined: the extension cannot tell "no such entry" from "user said no", so
probing learns nothing beyond what the user saw and decided.

## 6. The no-network property is not platform-guaranteed

The honest answer to the question SPEC.md raised: no primary source confirms
that `content_security_policy.extension_pages` with `connect-src 'none'`
constrains the service worker's own `fetch`. Chrome's documentation says the
extension-pages policy covers page and worker contexts, but its statements
about `fetch` are about host permissions and CORS, not about CSP, and the
W3C WebExtensions group has an open issue titled "fetch event in service worker
can bypass the limitation of extension's CSP". Content scripts are a separate
matter and definitely escape it: they run under the host page's CSP, not the
extension's.

So the design does not rely on CSP for the no-network claim. It does three
things instead:

1. Ship `connect-src 'none'` under `extension_pages` anyway — free, and it
   blocks the straightforward case.
2. Declare no `host_permissions` at all and no optional ones, so the only
   requests the extension can make without CORS cooperation are to itself.
   (A server that sets permissive CORS headers defeats this; see point 3.)
3. Treat exfiltration as possible and make it worthless. The extension only
   ever holds one approved entry, for as long as it takes to fill one form.
   That is the whole point of the one-entry-at-a-time design, and it is what
   actually bounds the damage.

The milestone's own done-check should include a direct test: a service worker
`fetch` to a CORS-permissive endpoint, with `connect-src 'none'` set, run on
current Chrome and Edge, and the result written down here. Until that test is
run, the README and store listings must not claim the extension *cannot* reach
the network — only that it does not, and that it carries no vault data to send.

## 7. Store listings and data collection

The app itself stays offline; nothing in this milestone adds network access to
the Flutter app, so `docs/privacy.html` keeps its "collects nothing" position
for the app.

Chrome Web Store data disclosures, for the extension listing:

- Personally identifiable information: no.
- Authentication information: **yes — used, not collected.** The extension
  handles one password or one-time code at a time to fill a form on the page
  the user is on. It is held in memory for that fill and not stored.
- Health, financial, personal communications, location, web history, user
  activity, website content: no.
- All three certifications are true and will be checked: data is not sold or
  transferred to third parties, is not used or transferred for any purpose
  unrelated to the item's single purpose, and is not used to determine
  creditworthiness or for lending.
- Single purpose statement: "Fills a login from the user's own locally
  installed Vaultify vault."
- Permission justifications: `nativeMessaging` to reach the installed Vaultify
  app; `activeTab` and `scripting` to fill the form on the tab the user
  invoked it on. No `tabs`, no `history`, no host permissions, no remote code.

Microsoft Partner Center asks the same questions in its own form and gets the
same answers; its listing must also state that the extension requires the
separately installed Vaultify desktop app to do anything.

## 8. What this design accepts

- A local attacker already running code as the user can impersonate the host.
  They gain the ability to raise approval prompts, not to read the vault.
- A hostile extension update can ask for an entry on the domain the user is
  visiting, and gets it if the user approves. One entry, visibly.
- The user can be fooled by their own entry named after a look-alike domain.
- The no-network property of the extension package is a property of what the
  code does, enforced by review of a small codebase, not a guarantee from the
  browser — until section 6's test says otherwise.

## 9. Windows only: why macOS is gated off (2026-12-03)

The bridge is enabled on Windows alone. `bridgeEnabledProvider` in
`lib/ui/bridge_scope.dart` tests `Platform.isWindows`, not "is desktop".

macOS is not merely unfinished, it is blocked three separate ways by the app
sandbox, and all three would have to be answered together:

1. `macos/Runner/Release.entitlements` sets `com.apple.security.app-sandbox`
   and does not grant `com.apple.security.network.server`, so
   `ServerSocket.bind` fails in a release build. `BridgeScope._start` catches
   and swallows that failure, which is why it never looked broken.
   `DebugProfile.entitlements` does grant `network.server`, which is why it
   never showed up in local development either.
2. A sandboxed app's `HOME` is its container, so `bridgeFile()` writes
   `bridge.json` under
   `~/Library/Containers/app.vaultify.vaultify/Data/Library/Application Support/Vaultify/`.
   The host is spawned by the browser outside that container and reads the
   real `~/Library/Application Support/Vaultify/`. The two paths never meet.
3. A sandboxed app cannot write the browser manifest into
   `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`; that
   write is redirected into the container, so no browser ever sees it.

Granting `network.server` answers only the first, so it is not a real option.

**The trade taken.** Keep the sandbox, gate the bridge. The sandbox is real
containment for the whole app, and giving it up to serve a platform SPEC.md
already ships as an unsigned preview is the wrong direction. It would also not
finish the job: there is no macOS installer, so registration would become
app-written manifest files, removal on delete, and a path that breaks whenever
the user moves the bundle — a milestone of its own. The gate also removes a
genuine defect, because macOS today behaves as if a browser connection were
possible when none is.

**Reversible.** If macOS becomes a supported platform, the follow-up is the
`network.server` entitlement, a handshake path both sides agree on, and
runtime self-registration of the manifest.

## Sources consulted for section 6

- [Manifest - Content Security Policy, Chrome for Developers](https://developer.chrome.com/docs/extensions/mv3/manifest/content_security_policy/)
- [Improve extension security, Chrome for Developers](https://developer.chrome.com/docs/extensions/develop/migrate/improve-security)
- [content_security_policy, MDN](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/content_security_policy)
- [w3c/webextensions issue 418: fetch event in service worker can bypass the limitation of extension's CSP](https://github.com/w3c/webextensions/issues/418)

## Verified during implementation (2026-12-01)

- `dart compile exe host/vaultify_host.dart` builds a 6.4 MB console binary
  from the Flutter package: `package:vaultify/core/extension/bridge_protocol.dart`
  imports only `dart:*`, so nothing Flutter is pulled in.
- The host's stdout carries framed messages and nothing else. Fed one framed
  lookup with no app running, it wrote exactly 44 bytes — a 4-byte length of 40
  followed by `{"v":1,"ok":false,"error":"unavailable"}` — printed no banner,
  wrote nothing to stderr and exited 0. This settles the last open question
  from SPEC.md's planning notes: a `dart compile exe` binary does not pollute
  the protocol stream.
