# Run after flutter build windows --release.
[CmdletBinding()]
param(
    [switch]$PortableOnly,
    [string]$InnoCompiler = (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    [string]$ReleaseTag,
    [string]$SigningThumbprint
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
if ($SigningThumbprint) {
    if (!$ReleaseTag -or $SigningThumbprint -notmatch '^[0-9A-Fa-f]{40}$') {
        throw 'Signing requires a matching release tag and certificate thumbprint.'
    }
    $signTool = (Get-Command signtool.exe -CommandType Application -ErrorAction Stop).Source
}

# The code signing key stays in the signing runner's certificate store.
function Set-SpaceManSignature([string]$Path) {
    if (!$SigningThumbprint) { return }
    & $signTool sign /sha1 $SigningThumbprint /fd SHA256 /tr http://timestamp.digicert.com /td SHA256 $Path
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
