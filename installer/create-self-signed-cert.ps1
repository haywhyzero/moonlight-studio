# Creates a local code-signing certificate so release builds can be signed
# without buying a certificate.
#
# A self-signed certificate proves the file has not changed since it was
# signed, but no Windows machine trusts it by default. SmartScreen will still
# warn about the setup until the certificate (or a public CA certificate) is
# trusted. Use it for local testing and for a private distribution where users
# can trust the certificate once; use a public CA for general distribution.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File installer\create-self-signed-cert.ps1
#   powershell ... -Force         # replace an existing certificate
#   powershell ... -TrustCurrentUser   # add it to this user's trusted roots
#
# Output:
#   installer\certs\self-signed.pfx  (private key, git-ignored)
#   installer\certs\self-signed.cer  (public certificate to distribute)

param(
    [string]$Subject = 'CN=Aerovyx Moonlight Studio (self-signed)',
    [string]$OutDir = (Join-Path $PSScriptRoot 'certs'),
    [string]$Password = '',
    [int]$ValidYears = 3,
    [switch]$Force,
    [switch]$TrustCurrentUser
)

$ErrorActionPreference = 'Stop'

# M14: no shipped default password. Generate one so a known-public password
# never protects a signing key on disk, and save it where the build reads it.
if ([string]::IsNullOrWhiteSpace($Password)) {
 $bytes = New-Object byte[] 32
 [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
 $Password = -join ($bytes | ForEach-Object { $_.ToString('x2') })
}

if (-not (Get-Command New-SelfSignedCertificate -ErrorAction SilentlyContinue)) {
    throw 'New-SelfSignedCertificate is unavailable. This needs Windows 10/11 PowerShell 5.1 or newer.'
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$pfxPath = Join-Path $OutDir 'self-signed.pfx'
$pwPath = Join-Path $OutDir 'self-signed.pfx.password'
$cerPath = Join-Path $OutDir 'self-signed.cer'

if ((Test-Path $pfxPath) -and -not $Force) {
    Write-Host "Reusing $pfxPath (pass -Force to replace it)." -ForegroundColor Yellow
    Write-Host "Password: $Password"
    exit 0
}

Write-Host "Creating a code-signing certificate: $Subject" -ForegroundColor Cyan
$cert = New-SelfSignedCertificate `
    -Type CodeSigningCert `
    -Subject $Subject `
    -KeyUsage DigitalSignature `
    -KeyExportPolicy Exportable `
    -KeyLength 2048 `
    -HashAlgorithm SHA256 `
    -CertStoreLocation 'Cert:\CurrentUser\My' `
    -NotAfter (Get-Date).AddYears($ValidYears)

$secure = ConvertTo-SecureString -String $Password -Force -AsPlainText
Export-PfxCertificate -Cert $cert -FilePath $pfxPath -Password $secure | Out-Null
Export-Certificate -Cert $cert -FilePath $cerPath | Out-Null
Set-Content -Path $pwPath -Value $Password -Encoding ascii -NoNewline

Write-Host "Wrote $pfxPath" -ForegroundColor Green
Write-Host "Wrote $cerPath" -ForegroundColor Green
Write-Host "Thumbprint: $($cert.Thumbprint)"
Write-Host "Password: $Password"

if ($TrustCurrentUser) {
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
        'Root', 'CurrentUser')
    $store.Open('ReadWrite')
    try {
        $store.Add($cert)
    }
    finally {
        $store.Close()
    }
    Write-Host 'Added the certificate to the current user trusted roots.' -ForegroundColor Yellow
    Write-Host 'Windows will still warn for other users and other machines.'
}

Write-Host ''
Write-Host 'To trust it on another test machine (run as administrator):' -ForegroundColor Cyan
Write-Host "  Import-Certificate -FilePath '$cerPath' -CertStoreLocation Cert:\LocalMachine\Root"
Write-Host ''
Write-Host 'For public distribution use a CA-issued certificate; a self-signed' -ForegroundColor Yellow
Write-Host 'certificate is not a substitute for one.'
