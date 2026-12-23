# Windows distribution

## Build and install

Run these commands from the repository root in 64-bit PowerShell with Flutter,
Rust, Visual Studio's C++ desktop tools and Inno Setup 6 available.

```powershell
flutter build windows --release
./tool/package_windows.ps1
```

Use `-InnoCompiler` to specify another path to ISCC.exe. Use `-PortableOnly`
to skip Inno Setup. Both formats include the Visual C++ runtime.

* `build/installer/SpaceMan-Windows-Setup.exe` installs for the current
  account with an optional desktop shortcut. The fixed AppId lets Inno
  Setup recognize upgrades. Use `/ALLUSERS` to upgrade an installation
  made for the whole machine.
* `build/installer/SpaceMan-Windows-Portable.zip` runs without installation.
  Extract the entire folder before starting SpaceMan.exe. Preferences and
  recent measurements still use the current user's local storage.

## Stable releases and signing

Keep `version` in pubspec.yaml and `AppUpdates.version` in lib/app_updates.dart
in sync. For example, `0.5.0+10` uses the stable tag `v0.5.0`. Use a new
three-part version for every public release. The Windows job checks the tag
and the tests compare the in-app version to pubspec.yaml.

Release builds can run unsigned. For signed builds, configure these two
repository variables on ontola/spaceman.

* `WINDOWS_SIGNING_RUNNER` is the label of an isolated Windows runner
  restricted to trusted release workflows. Protect the v* tag namespace.
  Preinstall Inno Setup 6 and the Windows SDK with SignTool on PATH.
* `WINDOWS_SIGNING_THUMBPRINT` identifies the public code-signing certificate
  in that runner user's certificate store. The runner must be able to sign
  with the corresponding key. Keep the private key out of Git and Actions
  variables.

The job uses the signing runner only on protected release tags in the
upstream repository. Pull requests and development builds use hosted runners.
When configured, the job signs and verifies SpaceMan.exe before packaging and
the installer after compilation. Incomplete configuration, a signing failure
or a mismatched release tag stops the stable release. See [Microsoft's
SignTool reference](https://learn.microsoft.com/en-us/windows/win32/seccrypto/signtool).

## Update behavior

The update check reads [GitHub's latest stable release](https://docs.github.com/en/rest/releases/releases#get-the-latest-release).
It sends no scan results, file names or process history. Users can
open the release page manually. Automatic installation requires a Windows
per-user installation. Portable builds and machine-wide installs use the
manual route.

The automatic route requires the release's SHA-256 digest and size (from
GitHub's API over HTTPS), the expected product name and a newer version
matching the release. An unsigned installation accepts an unsigned or signed
installer that matches the digest. Once SpaceMan is signed, the installer must
carry a valid signature from the same leaf certificate, so signing a release
also pins every later update to that certificate. On quit, a separate
Windows PowerShell process waits for SpaceMan to exit, locks and rechecks the
installer, then performs an unattended in-place upgrade without restarting
Windows or closing other apps. Missing verification data, blocked PowerShell
or a rotated certificate requires a manual upgrade. After a certificate
rotation, install the first release signed with the new certificate manually.

Before enabling automatic installation for a release, test the full sequence
on a disposable Windows account with two consecutively signed releases.
Confirm that an unsigned or modified installer cannot run, cancelling an
update leaves the existing installation untouched, and quitting installs
the next version without a new launch or lost settings.

## Prepare a WinGet submission

Use the exact published installer so the SHA-256 digest matches the download.
Generate the manifests locally. Replace the sample version below with the
actual release version.

```powershell
./tool/winget_manifest.ps1 -Installer C:\Downloads\SpaceMan-Windows-Setup.exe
winget validate --manifest .\build\winget\manifests\o\Ontola\SpaceMan\0.5.0
```

Test the package in a clean Windows environment and follow the
[WinGet submission process](https://learn.microsoft.com/en-us/windows/package-manager/package/repository)
with the generated directory under `manifests/o/Ontola/SpaceMan`. The
script does not publish anything. Once the submission is accepted,
users can install it with `winget install --id Ontola.SpaceMan --exact`.
