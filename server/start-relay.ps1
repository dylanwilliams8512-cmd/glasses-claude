# Starts the glasses relay on Windows.
# - Keeps the token in %USERPROFILE%\.glasses-relay\token (outside the repo, never committed).
#   On first run it creates one and prints it ONCE so you can paste it into the phone app.
# - Always binds to 127.0.0.1. The phone reaches it through Tailscale Serve, which adds a real HTTPS
#   certificate (iOS blocks plain http to Tailscale 100.x addresses). One-time, in an Admin terminal:
#     tailscale serve --bg 8787
#   Then the phone uses https://<this-pc>.<tailnet>.ts.net
# Usage:  powershell -ExecutionPolicy Bypass -File start-relay.ps1 [-Port 8787] [-ShowToken]

param(
    [int]$Port = 8787,
    [switch]$ShowToken
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dir = Join-Path $env:USERPROFILE '.glasses-relay'
$tokenFile = Join-Path $dir 'token'

if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }

if (-not (Test-Path $tokenFile)) {
    $token = (& node (Join-Path $here 'relay.mjs') --new-token).Trim()
    Set-Content -Path $tokenFile -Value $token -Encoding ascii -NoNewline
    # Only the current user can read the token file.
    icacls $tokenFile /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
    Write-Host "New relay token (paste into the phone app's Settings, then clear this window):"
    Write-Host $token
} elseif ($ShowToken) {
    Write-Host (Get-Content $tokenFile -Raw)
}

$relayHost = '127.0.0.1'
$tailscale = Get-Command tailscale -ErrorAction SilentlyContinue
if ($tailscale) {
    $dns = (& tailscale status --json 2>$null | ConvertFrom-Json).Self.DNSName
    if ($dns) { Write-Host "Phone address (after 'tailscale serve --bg $Port'): https://$($dns.TrimEnd('.'))" }
} else {
    Write-Host "Tailscale not found: the relay is reachable from this PC only."
}

$env:GLASSES_TOKEN = (Get-Content $tokenFile -Raw).Trim()
$env:GLASSES_HOST = $relayHost
$env:GLASSES_PORT = "$Port"

Write-Host "Starting glasses relay on http://$($relayHost):$Port (Ctrl+C to stop)"
& node (Join-Path $here 'relay.mjs')
