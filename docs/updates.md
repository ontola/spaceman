# Updates

SpaceMan keeps itself up to date. At start (after 5 seconds) and every 12
hours it reads `SpaceMan-update.json` from the latest GitHub release:

```json
{
  "version": "0.3.0",
  "notes": "https://github.com/ontola/spaceman/releases/tag/v0.3.0",
  "assets": {
    "macos": { "url": ".../SpaceMan-macOS.dmg", "sha256": "...", "size": 123 },
    "windows": { "url": "...", "sha256": "...", "size": 123 },
    "android": { "url": "...", "sha256": "...", "size": 123 },
    "linux-appimage": { "url": "...", "sha256": "...", "size": 123 }
  }
}
```

CI writes this file for every release (job `publish`). If the version is
newer than the running app, SpaceMan downloads the file for its platform,
checks the SHA-256, and shows a banner. Help (?) shows the version, a
**Check now** button and the **Update automatically** switch.

| Platform | How it updates |
| --- | --- |
| macOS | Downloads the .dmg, copies the app next to the installed one and checks it is signed by Ontola's Developer ID (team `Q9WPWRTU7G`). On **Restart now**, or when you quit, the new app takes the old one's place. Homebrew installs update the same way; the cask says `auto_updates true`. |
| Windows | Downloads the installer and runs it silently (`/SILENT /RELAUNCH=1`), which closes SpaceMan, installs over it and starts it again. On quit it runs with `/VERYSILENT`. Installs for all users get one admin prompt. winget sees the new version from the uninstall entry. |
| Android | **Update** downloads the APK and gives it to the system installer. The first time Android asks to allow installing from SpaceMan and to confirm; once SpaceMan installed itself, Android 12+ updates without asking. |
| Linux | The AppImage replaces itself. The tarball only links to the download. |

Copies that cannot replace themselves (run from the disk image, in a folder
you cannot write to, a zip on Windows, the Linux tarball) get a **Download**
button instead. Debug builds (`flutter run`) never check unless
`SPACEMAN_UPDATE_FEED` is set.

## Releasing

1. Set `version:` in `pubspec.yaml` to the new version and merge.
2. Tag `v<version>` on that commit. CI fails if the tag and pubspec differ,
   since the app would otherwise keep offering the same update.
3. CI publishes the release with `SpaceMan-update.json`; running copies pick
   it up within 12 hours, or at their next start.
4. Bump `version` and `sha256` in `ontola/homebrew-tap` (`Casks/spaceman.rb`)
   for new Homebrew installs.

## Android signing key

Android only installs an update signed with the same key as the installed
app. Until the secrets below exist, CI signs with a throwaway debug key that
changes every build, so APK updates fail. Run once on your own machine:

```sh
tool/android_release_key.sh ~/spaceman-release.jks   # password goes to ~/spaceman-release.jks.password
```

It makes the key and sets `ANDROID_KEYSTORE`, `ANDROID_KEYSTORE_PASSWORD`,
`ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD` on the repository. Keep the
.jks and its password safe: without them no update can reach existing
installs. Copies installed before this key (v0.2.0 and older) have to be
uninstalled once; SpaceMan says so when the update fails for that reason.

## Windows signing

The installer is not code signed. Updates still work: SpaceMan downloads the
installer itself, so Windows adds no "downloaded from the internet" mark and
SmartScreen does not interrupt. What signing would add:

- The SHA-256 check proves the download is what the release published, but
  both come from the same GitHub release. With a signature, SpaceMan could
  also check that Ontola made it, so someone who got into the repository
  could not ship an update without also having the certificate.
- Installs for all users show "Unknown publisher" in the admin prompt.
- Some antivirus software is more suspicious of unsigned installers.

## Testing an update

Point a build at another feed with `SPACEMAN_UPDATE_FEED` (a URL or a local
file) and give it an older version, for example on macOS:

```sh
flutter build macos --release --build-name 0.0.1
SPACEMAN_UPDATE_FEED=https://github.com/ontola/spaceman/releases/download/dev/SpaceMan-update.json \
  build/macos/Build/Products/Release/SpaceMan.app/Contents/MacOS/SpaceMan
```

It offers the dev build, downloads it and replaces itself on **Restart now**.
