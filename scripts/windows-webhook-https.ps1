param([switch]$Cleanup)
$ErrorActionPreference = 'Stop'
# Never change a persistent runner's trust store, including on manual invocation.
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Webhook TLS trust is restricted to disposable GitHub-hosted runners'
}
$folder = Join-Path $env:RUNNER_TEMP 'swiftmcp-webhook-tls'
$thumbFile = Join-Path $folder 'thumbprint.txt'
$processFile = Join-Path $folder 'process.json'
function Clear-FixtureTrust {
    if (Test-Path $processFile) {
        $identity = Get-Content -Raw $processFile | ConvertFrom-Json
        $owned = Get-Process -Id $identity.id -ErrorAction SilentlyContinue
        if ($owned -and $owned.ProcessName -eq 'swift' -and
            $owned.StartTime.ToUniversalTime().Ticks -eq $identity.started) {
            & taskkill /PID $owned.Id /T /F | Out-Null
        }
    }
    if (Test-Path $thumbFile) {
        $thumb = (Get-Content -Raw $thumbFile).Trim()
        if ($thumb -notmatch '^[A-Fa-f0-9]{40}$') { throw 'Invalid fixture thumbprint' }
        $path = "Cert:\CurrentUser\Root\$thumb"
        if (Test-Path $path) { Remove-Item $path }
    }
    if (Test-Path $folder) { Remove-Item -Recurse -Force $folder }
}
if ($Cleanup) { Clear-FixtureTrust; exit 0 }
if (Test-Path $folder) { throw 'Fixture directory already exists' }
New-Item -ItemType Directory $folder | Out-Null
try {
    # Fresh non-CA leaf/key, valid for one day, outside the source tree. No
    # committed signing key and no reusable trust shared between jobs.
    $openssl = Join-Path $env:ProgramFiles 'Git/usr/bin/openssl.exe'
    $certPath = Join-Path $folder 'cert.pem'
    & $openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout (Join-Path $folder 'key.pem') `
        -out $certPath -subj '/CN=SwiftMCP ephemeral loopback' `
        -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -addext 'basicConstraints=critical,CA:FALSE'
    if ($LASTEXITCODE -ne 0) { throw 'Fixture certificate generation failed' }
    $pem = Get-Content -Raw $certPath
    $der = [Convert]::FromBase64String(($pem -replace '-----BEGIN CERTIFICATE-----|-----END CERTIFICATE-----|\s', ''))
    $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($der)
    # Persist cleanup identity before adding trust. The always() step can remove
    # it even when this shell is cancelled before reaching finally.
    Set-Content $thumbFile $cert.Thumbprint
    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'CurrentUser')
    $store.Open('ReadWrite')
    try { $store.Add($cert) } finally { $store.Close() }
    $env:SSL_CERT_FILE = $certPath
    $env:SWIFTMCP_WEBHOOK_TLS = $folder
    $runner = Start-Process -FilePath (Get-Command swift).Source -NoNewWindow -PassThru -ArgumentList @(
        'test', '--build-system', 'swiftbuild', '--skip-build', '--filter', 'WebhookHTTPSRetirementTests'
    )
    @{ id = $runner.Id; started = $runner.StartTime.ToUniversalTime().Ticks } |
        ConvertTo-Json | Set-Content $processFile
    if (-not $runner.WaitForExit(240000)) { throw 'Windows HTTPS test exceeded its four-minute process limit' }
    if ($runner.ExitCode -ne 0) { throw 'Windows pooled HTTPS retirement tests failed' }
    $proof = Join-Path $folder 'completed.txt'
    if (-not (Test-Path $proof)) { throw 'Windows HTTPS test did not execute to completion' }
    Write-Host ('Windows pooled HTTPS evidence: ' + (Get-Content -Raw $proof))
} finally {
    Remove-Item Env:SSL_CERT_FILE -ErrorAction SilentlyContinue
    Remove-Item Env:SWIFTMCP_WEBHOOK_TLS -ErrorAction SilentlyContinue
    Clear-FixtureTrust
}
