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
in sync. For example, `0.5.1+11` uses the stable tag `v0.5.1`. Use a new
three-part version for every public release. The Windows job checks the tag
and the tests compare the in-app version to pubspec.yaml.

Release builds can run unsigned. Signed releases use [Azure Artifact
Signing](https://learn.microsoft.com/azure/artifact-signing/quickstart)
(Basic tier, for Argu B.V.). The private key stays in Microsoft's HSM and
the certificate renews daily and is valid for 72 hours, so nothing
secret is stored in GitHub. One-time setup:

1. In an Azure subscription, create an Artifact Signing account, complete
   the organization identity validation for Argu B.V. and create a Public
   Trust certificate profile.
2. Create a Microsoft Entra app registration. Give it the *Artifact Signing
   Certificate Profile Signer* role on the account, and add a GitHub
   federated credential for repository `ontola/spaceman`, entity type
   *Environment*, name `windows-signing`.
3. In the repository settings, create the environment `windows-signing` and
   allow only tags matching `v*`. Protect the `v*` tag namespace with a rule.
4. Add these repository variables (none of them is secret):
   `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`,
   `ARTIFACT_SIGNING_ENDPOINT` (for example `https://weu.codesigning.azure.net`
   for West Europe), `ARTIFACT_SIGNING_ACCOUNT` and `ARTIFACT_SIGNING_PROFILE`.

Only protected release tags in the upstream repository use the environment
and sign. Pull requests and development builds stay unsigned. Without
`ARTIFACT_SIGNING_ACCOUNT` a release builds unsigned. When configured, the
job signs and verifies SpaceMan.exe before packaging and the installer after
compilation. A signing failure or a mismatched release tag stops the release.
See [Microsoft's SignTool reference](https://learn.microsoft.com/en-us/windows/win32/seccrypto/signtool).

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
carry a valid signature from the same publisher: either the same certificate,
or a certificate from Microsoft's Artifact Signing CA with the same durable
identity EKU (`1.3.6.1.4.1.311.97.*`, unique to the identity validation). See
[Artifact Signing certificate management](https://learn.microsoft.com/azure/artifact-signing/concept-certificate-management). On quit, a separate
Windows PowerShell process waits for SpaceMan to exit, locks and rechecks the
installer, then performs an unattended in-place upgrade without restarting
Windows or closing other apps. Missing verification data, blocked PowerShell
or a new identity validation requires a manual upgrade. After such a change,
install the first release signed with the new identity manually.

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
winget validate --manifest .\build\winget\manifests\o\Ontola\SpaceMan\0.5.1
```

Test the package in a clean Windows environment and follow the
[WinGet submission process](https://learn.microsoft.com/en-us/windows/package-manager/package/repository)
with the generated directory under `manifests/o/Ontola/SpaceMan`. The
script does not publish anything. Once the submission is accepted,
users can install it with `winget install --id Ontola.SpaceMan --exact`.
