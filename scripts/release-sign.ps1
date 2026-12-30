# Signs a server release so that Self-Update accepts it. Needs PowerShell 7 on Windows.
#
#   pwsh scripts/release-sign.ps1 new-release-key
#       Creates the release key in the Windows key store of this user. It cannot
#       be exported. Prints the public key.
#   pwsh scripts/release-sign.ps1 new-reserve-key -ReserveKey <file>
#       Creates the reserve key as a password-protected PKCS#8 file for offline
#       storage. Prints the public key.
#   pwsh scripts/release-sign.ps1 sign -Zip <file> -Build <n> [-ReserveKey <file>]
#       Writes <file>.sig and checks it against the public keys in the source.
#
# Both public keys belong into UPDATE_PUBLIC_KEYS in src/mx.Logic.SelfUpdate.pas.
param(
  [Parameter(Mandatory, Position = 0)]
  [ValidateSet('new-release-key', 'new-reserve-key', 'sign')]
  [string]$Command,
  [string]$Zip,
  [int]$Build,
  [string]$ReserveKey
)
$ErrorActionPreference = 'Stop'
$KeyName = 'mxLore release signing'
$Sha256 = [Security.Cryptography.HashAlgorithmName]::SHA256
$Source = Join-Path $PSScriptRoot '../src/mx.Logic.SelfUpdate.pas'

function Stop-With([string]$Message) { [Console]::Error.WriteLine("ERROR: $Message"); exit 1 }

# CNG ECCPUBLICBLOB: magic ECS1, key length 32, X, Y
function Get-PublicBlob($Key) {
  $q = $Key.ExportParameters($false).Q
  [Convert]::ToBase64String([byte[]](0x45, 0x43, 0x53, 0x31, 32, 0, 0, 0) + $q.X + $q.Y)
}

function Read-Password([string]$Prompt) {
  [Net.NetworkCredential]::new('', (Read-Host $Prompt -AsSecureString)).Password
}

switch ($Command) {
  'new-release-key' {
    if ([Security.Cryptography.CngKey]::Exists($KeyName)) { Stop-With "the key '$KeyName' exists already" }
    $p = [Security.Cryptography.CngKeyCreationParameters]::new()
    $p.ExportPolicy = [Security.Cryptography.CngExportPolicies]::None
    $cng = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256, $KeyName, $p)
    "Release key created. Public key:"
    Get-PublicBlob ([Security.Cryptography.ECDsaCng]::new($cng))
  }

  'new-reserve-key' {
    if (-not $ReserveKey) { Stop-With 'name the file with -ReserveKey' }
    # .NET resolves relative paths against another folder than PowerShell
    $ReserveKey = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReserveKey)
    if (Test-Path $ReserveKey) { Stop-With "$ReserveKey exists already" }
    $pw = Read-Password 'New password (at least 12 characters)'
    if ($pw.Length -lt 12) { Stop-With 'the password is too short' }
    if ($pw -cne (Read-Password 'Repeat the password')) { Stop-With 'the passwords differ' }
    $key = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $pbe = [Security.Cryptography.PbeParameters]::new(
      [Security.Cryptography.PbeEncryptionAlgorithm]::Aes256Cbc, $Sha256, 600000)
    [IO.File]::WriteAllText($ReserveKey, $key.ExportEncryptedPkcs8PrivateKeyPem($pw.ToCharArray(), $pbe))
    "Reserve key written to $ReserveKey. Public key:"
    Get-PublicBlob $key
  }

  'sign' {
    if (-not $Zip -or -not (Test-Path $Zip)) { Stop-With "package not found: $Zip" }
    if ($Build -le 0) { Stop-With 'name the build number with -Build' }
    if ($ReserveKey) {
      if (-not (Test-Path $ReserveKey)) { Stop-With "$ReserveKey not found" }
      $key = [Security.Cryptography.ECDsa]::Create()
      try { $key.ImportFromEncryptedPem([IO.File]::ReadAllText($ReserveKey), (Read-Password 'Password of the reserve key')) }
      catch { Stop-With 'wrong password or damaged key file' }
    } else {
      if (-not [Security.Cryptography.CngKey]::Exists($KeyName)) { Stop-With "no key '$KeyName' for this Windows user" }
      $key = [Security.Cryptography.ECDsaCng]::new([Security.Cryptography.CngKey]::Open($KeyName))
    }

    # The server only knows the keys compiled into it
    $known = [regex]::Matches([IO.File]::ReadAllText($Source), "'(RUNTMSAAAA[A-Za-z0-9+/=]{86})',?\s+//") |
      ForEach-Object { $_.Groups[1].Value }
    if (@($known).Count -ne 2) { Stop-With "expected 2 public keys in $Source, found $(@($known).Count)" }
    if ($known -cnotcontains (Get-PublicBlob $key)) { Stop-With 'this key is not in UPDATE_PUBLIC_KEYS' }

    $sha = (Get-FileHash $Zip -Algorithm SHA256).Hash.ToLower()
    $payload = [Text.Encoding]::UTF8.GetBytes(
      "{`"purpose`":`"mxlore-server-update`",`"build`":$Build,`"sha256`":`"$sha`"}")
    $signature = $key.SignData($payload, $Sha256)
    if (-not $key.VerifyData($payload, $signature, $Sha256)) { Stop-With 'the new signature does not verify' }
    [IO.File]::WriteAllText("$((Resolve-Path $Zip).Path).sig",
      [Convert]::ToBase64String($payload) + '.' + [Convert]::ToBase64String($signature) + "`n")
    "Signed: build $Build, SHA-256 $sha"
  }
}
