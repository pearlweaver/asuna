# Perla

Perla is a Flutter companion app (Linux desktop and Android) for the local AI
companion daemon in this repository. It talks to the daemon over its HTTP API:
chat, history, reminders, drive and actions.

## Run

```bash
flutter run -d linux
```

## Build

```bash
flutter build linux
flutter build apk
```

Linux builds need `make` and `pkg-config` on `PATH` (both are in nixpkgs, e.g.
`nix shell nixpkgs#gnumake nixpkgs#pkg-config -c flutter build linux`). The
Android build needs an Android SDK with `ANDROID_HOME` set.

## Configuration

- **Server URL**: `AppSettings.serverUrl` in `lib/core/settings/settings_repository.dart`,
  persisted in the app database's key/value table under `settings.serverUrl`.
  It defaults to `http://127.0.0.1:8443`, the daemon's loopback address.
- **Token**: the daemon-issued session token, stored in the platform keystore
  via `flutter_secure_storage` (key `perla.sessionToken`). On Linux the app can
  also read the daemon's device-local secret from
  `~/.config/perla/secrets/local-token`, so the same user is authenticated
  without a password.

## Assets

- Visual references live in `sao_ui_refs/` at the repository root. That folder
  is reference-only and gitignored; extracted assets are committed under
  `assets/` instead.
- The fonts in `assets/fonts/` are personal-use fan-made fonts.

## Known limitations

- No push notifications when the laptop running the daemon is off.
- Reply notifications only work while the app process is alive.
- No voice input on Linux.
- The send outbox persists text only: a queued attachment or voice clip is
  kept in memory for the current session, so after an app restart only the
  message text is re-sent.
- The app talks plain HTTP (cleartext) to the personal daemon, which is why
  Android has `usesCleartextTraffic` enabled. Use it only against your own
  daemon, e.g. over Tailscale.
