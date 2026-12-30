param([switch]$Cleanup)
$ErrorActionPreference = 'Stop'
# Never change a persistent runner's trust store, including on manual invocation.
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Webhook TLS trust is restricted to disposable GitHub-hosted runners'
}
$folder = Join-Path $env:RUNNER_TEMP 'swiftmcp-webhook-tls'
$thumbFile = Join-Path $folder 'thumbprint.txt'
$processFile = Join-Path $folder 'process.json'
$certutil = Join-Path $env:SystemRoot 'System32/certutil.exe'
function Resolve-FixtureExecutable([string]$Name) {
    $resolved = Get-Command $Name -All -CommandType Application |
        Where-Object { $_.Source -notmatch '(?i)[\\/]WindowsApps[\\/]' } |
        Select-Object -First 1 -ExpandProperty Source
    if ([string]::IsNullOrWhiteSpace($resolved) -or
        -not [System.IO.Path]::IsPathFullyQualified($resolved) -or
        -not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "Fixture executable $Name must resolve to one existing absolute path outside WindowsApps"
    }
    return $resolved
}
function Invoke-TrustCommand([string[]]$CommandArguments) {
    $command = Start-Process -FilePath $certutil -ArgumentList $CommandArguments -NoNewWindow -PassThru
    @{ id = $command.Id; started = $command.StartTime.ToUniversalTime().Ticks } |
        ConvertTo-Json | Set-Content $processFile
    try {
        if (-not $command.WaitForExit(30000)) {
            $command.Kill($true)
            throw 'Fixture certutil command exceeded 30 seconds'
        }
        if ($command.ExitCode -ne 0) { throw "Fixture certutil failed ($($command.ExitCode))" }
    } finally { $command.Dispose() }
}
function Clear-FixtureTrust {
    if (Test-Path $processFile) {
        $identity = Get-Content -Raw $processFile | ConvertFrom-Json
        $owned = Get-Process -Id $identity.id -ErrorAction SilentlyContinue
        if ($owned -and $owned.ProcessName -in @('swift', 'certutil') -and
            $owned.StartTime.ToUniversalTime().Ticks -eq $identity.started) {
            & taskkill /PID $owned.Id /T /F | Out-Null
        }
    }
    if (Test-Path $thumbFile) {
        $thumb = (Get-Content -Raw $thumbFile).Trim()
        if ($thumb -notmatch '^[A-Fa-f0-9]{40}$') { throw 'Invalid fixture thumbprint' }
        $path = "Cert:\LocalMachine\Root\$thumb"
        if (Test-Path $path) {
            Write-Host 'Webhook HTTPS phase: remove exact disposable-machine trust'
            Invoke-TrustCommand -CommandArguments @('-delstore', 'Root', $thumb)
        }
    }
    if (Test-Path $folder) { Remove-Item -Recurse -Force $folder }
    Write-Host 'Webhook HTTPS phase: cleanup complete'
}
if ($Cleanup) { Clear-FixtureTrust; exit 0 }
if (Test-Path $folder) { throw 'Fixture directory already exists' }
New-Item -ItemType Directory $folder | Out-Null
try {
    # Resolve before changing trust; the Swift child must not rely on Windows
    # environment-key casing or Foundation executable-permission heuristics.
    $env:SWIFTMCP_WEBHOOK_PYTHON = Resolve-FixtureExecutable 'python.exe'
    $swift = Resolve-FixtureExecutable 'swift.exe'
    Write-Host ('Webhook HTTPS phase: Python resolved to ' + $env:SWIFTMCP_WEBHOOK_PYTHON)
    & $env:SWIFTMCP_WEBHOOK_PYTHON --version
    if ($LASTEXITCODE -ne 0) { throw 'Fixture Python executable probe failed' }
    # Fresh non-CA leaf/key, valid for one day, outside the source tree. No
    # committed signing key and no reusable trust shared between jobs.
    Write-Host 'Webhook HTTPS phase: generate ephemeral loopback certificate'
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
    # Same noninteractive machine-store path exercised by #482. The guard
    # above rejects persistent/operator machines before any trust mutation.
    Write-Host 'Webhook HTTPS phase: install disposable-machine trust (noninteractive)'
    Invoke-TrustCommand -CommandArguments @('-addstore', '-f', 'Root', ('"' + $certPath + '"'))
    Write-Host 'Webhook HTTPS phase: trust installed'
    $env:SSL_CERT_FILE = $certPath
    $env:SWIFTMCP_WEBHOOK_TLS = $folder
    Write-Host 'Webhook HTTPS phase: start isolated Swift test (four-minute limit)'
    $runner = Start-Process -FilePath $swift -NoNewWindow -PassThru -ArgumentList @(
        'test', '--disable-xctest', '--disable-index-store', '--build-system', 'swiftbuild',
        '--skip-build', '--filter', 'WebhookHTTPSRetirementTests'
    )
    @{ id = $runner.Id; started = $runner.StartTime.ToUniversalTime().Ticks } |
        ConvertTo-Json | Set-Content $processFile
    if (-not $runner.WaitForExit(240000)) { throw 'Windows HTTPS test exceeded its four-minute process limit' }
    if ($runner.ExitCode -ne 0) { throw 'Windows pooled HTTPS retirement tests failed' }
    Write-Host 'Webhook HTTPS phase: Swift test exited successfully; verify execution marker'
    $proof = Join-Path $folder 'completed.txt'
    if (-not (Test-Path $proof)) { throw 'Windows HTTPS test did not execute to completion' }
    Write-Host ('Windows pooled HTTPS evidence: ' + (Get-Content -Raw $proof))
    $pressureProof = Join-Path $folder 'pressure-completed.txt'
    if (-not (Test-Path $pressureProof)) { throw 'Windows real-session pressure test did not complete' }
    Write-Host ('Windows webhook pressure evidence: ' + (Get-Content -Raw $pressureProof))
} finally {
    Remove-Item Env:SSL_CERT_FILE -ErrorAction SilentlyContinue
    Remove-Item Env:SWIFTMCP_WEBHOOK_TLS -ErrorAction SilentlyContinue
    Remove-Item Env:SWIFTMCP_WEBHOOK_PYTHON -ErrorAction SilentlyContinue
    Clear-FixtureTrust
}
