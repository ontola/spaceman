# Generate manifests locally from the exact published installer.
[CmdletBinding()]
param(
    [string]$Installer = (Join-Path $PSScriptRoot '..\build\installer\SpaceMan-Windows-Setup.exe')
)

$ErrorActionPreference = 'Stop'
$file = Get-Item -LiteralPath $Installer
$info = $file.VersionInfo
if ($file.Name -ne 'SpaceMan-Windows-Setup.exe' -or $info.ProductName.TrimEnd() -cne 'SpaceMan') {
    throw 'Select the original SpaceMan Windows installer.'
}
$version = [Version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart).ToString()
$id = 'Ontola.SpaceMan'
$hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
$dir = Join-Path $PSScriptRoot "..\build\winget\manifests\o\Ontola\SpaceMan\$version"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$release = "https://github.com/ontola/spaceman/releases/download/v$version"
$schema = '1.10.0'

@"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.version.${schema}.schema.json

PackageIdentifier: $id
PackageVersion: $version
DefaultLocale: en-US
ManifestType: version
ManifestVersion: $schema
"@ | Set-Content -LiteralPath (Join-Path $dir "$id.yaml") -Encoding utf8

@"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.defaultLocale.${schema}.schema.json

PackageIdentifier: $id
PackageVersion: $version
PackageLocale: en-US
Publisher: Ontola
PublisherUrl: https://github.com/ontola
PublisherSupportUrl: https://github.com/ontola/spaceman/issues
PackageName: SpaceMan
PackageUrl: https://ontola.github.io/spaceman/
License: MIT
LicenseUrl: https://github.com/ontola/spaceman/blob/v$version/LICENSE
ShortDescription: Explore disk usage, clean up files and monitor system performance.
ManifestType: defaultLocale
ManifestVersion: $schema
"@ | Set-Content -LiteralPath (Join-Path $dir "$id.locale.en-US.yaml") -Encoding utf8

@"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.installer.${schema}.schema.json

PackageIdentifier: $id
PackageVersion: $version
InstallerType: inno
Scope: user
UpgradeBehavior: install
InstallerSwitches:
  Custom: /CURRENTUSER /NORESTART
ProductCode: '{2B6E8E87-06E4-4A7A-9915-1DE77E8A7F76}_is1'
Installers:
- Architecture: x64
  InstallerUrl: $release/SpaceMan-Windows-Setup.exe
  InstallerSha256: $hash
ManifestType: installer
ManifestVersion: $schema
"@ | Set-Content -LiteralPath (Join-Path $dir "$id.installer.yaml") -Encoding utf8

Write-Output "Manifests generated. Validate with winget validate --manifest '$dir'."
