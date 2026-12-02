# Windows packaging

`vaultify.iss` is the Inno Setup script that builds
`Vaultify-<version>-Setup.exe`. Build it with:

```
flutter build windows --release
mkdir build\host
dart compile exe host/vaultify_host.dart -o build/host/vaultify_host.exe
iscc windows\packaging\vaultify.iss /DAppVersion=1.0.0
```

## Browser extension bridge

The installer also installs the native messaging host, which is what lets the
browser extension reach the app:

- `vaultify_host.exe` goes next to `vaultify.exe` in the install folder.
- `vaultify_host.json`, the native messaging manifest, goes beside it. Its
  `"path"` is relative to the manifest, so the same file works for a per-user
  and an all-users install.
- Registry values under `Software\Google\Chrome\NativeMessagingHosts` and
  `Software\Microsoft\Edge\NativeMessagingHosts` point the browsers at that
  manifest. They are written in `HKCU` for a per-user install and `HKLM` for an
  all-users one, and removed on uninstall.

**Before release, `allowed_origins` in `vaultify_host.json` must list the
extension's published ID.** The placeholder there is deliberately invalid, so
an unreleased build fails loudly rather than trusting any extension. To test
against a locally loaded unpacked extension, copy its ID from
`chrome://extensions` into that file.
