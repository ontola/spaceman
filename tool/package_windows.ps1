# Run after flutter build windows --release.
[CmdletBinding()]
param(
    [switch]$PortableOnly,
    [string]$InnoCompiler = (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    [string]$ReleaseTag,
    # metadata.json for Azure Artifact Signing (endpoint, account, profile).
    [string]$SigningMetadata,
    # Azure.CodeSigning.Dlib.dll from the Microsoft.ArtifactSigning.Client package.
    [string]$SigningDlib
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$release = Join-Path $root 'build\windows\x64\runner\Release'
$exe = Join-Path $release 'SpaceMan.exe'
$out = Join-Path $root 'build\installer'
$version = (Select-String -LiteralPath (Join-Path $root 'pubspec.yaml') -Pattern '^version:\s*(\d+\.\d+\.\d+)(?:\+\d+)?\s*$').Matches[0].Groups[1].Value
if (!$version -or ($ReleaseTag -and $ReleaseTag -cne "v$version")) {
    throw "Release tag must match the stable pubspec.yaml version (v$version)."
}
if (!(Test-Path -LiteralPath $exe -PathType Leaf)) {
    throw 'Build the Windows release before packaging.'
}
if ($SigningMetadata -or $SigningDlib) {
    if (!$ReleaseTag -or !(Test-Path -LiteralPath $SigningMetadata -PathType Leaf) -or
        !(Test-Path -LiteralPath $SigningDlib -PathType Leaf)) {
        throw 'Signing requires a matching release tag, signing metadata and the Artifact Signing dlib.'
    }
    $signTool = Get-Command signtool.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if (!$signTool) {
        # Hosted runners have the Windows SDK, but not on PATH.
        $signTool = Get-ChildItem -Path (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin\*\x64\signtool.exe') |
            Sort-Object { [Version]$_.Directory.Parent.Name } | Select-Object -Last 1 -ExpandProperty FullName
    }
    if (!$signTool) { throw 'SignTool not found. Install the Windows SDK.' }
}

# Azure Artifact Signing keeps the key in Microsoft's HSM. The dlib signs with
# the Azure login of the release job; certificates are valid for 72 hours, so the
# timestamp keeps signatures valid afterwards.
function Set-SpaceManSignature([string]$Path) {
    if (!$SigningMetadata) { return }
    & $signTool sign /v /fd SHA256 /tr http://timestamp.acs.microsoft.com /td SHA256 /dlib $SigningDlib /dmdf $SigningMetadata $Path
    if ($LASTEXITCODE -ne 0) { throw "Signing failed for $Path" }
    & $signTool verify /pa /v $Path
    if ($LASTEXITCODE -ne 0) { throw "Signature verification failed for $Path" }
}

# Ship the runtime side by side for PCs without the Visual C++ redistributable.
foreach ($dll in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
    Copy-Item -LiteralPath (Join-Path $env:WINDIR "System32\$dll") -Destination $release
}
Set-SpaceManSignature $exe
New-Item -ItemType Directory -Force -Path $out | Out-Null
$portable = Join-Path $out 'SpaceMan-Windows-Portable.zip'
Compress-Archive -Path (Join-Path $release '*') -DestinationPath $portable -Force
if (!$PortableOnly) {
    & $InnoCompiler "/DAppVersion=$version" (Join-Path $root 'windows\installer\spaceman.iss')
    if ($LASTEXITCODE -ne 0) { throw 'Inno Setup failed.' }
    Set-SpaceManSignature (Join-Path $out 'SpaceMan-Windows-Setup.exe')
}
