$ErrorActionPreference = "Stop"
# Report native failures with the original exit code in both PowerShell editions.
$PSNativeCommandUseErrorActionPreference = $false

function Invoke-CheckedCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [string]$Command,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    Write-Host ""
    Write-Host "============================================================"
    Write-Host $Name
    Write-Host "============================================================"

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    & $Command @Arguments
    $exitCode = $LASTEXITCODE
    $stopwatch.Stop()

    Write-Host ""
    Write-Host "Duration: $($stopwatch.Elapsed)"
    Write-Host "Exit code: $exitCode"

    if ($exitCode -ne 0) {
        Write-Host "$Name failed with exit code $exitCode."
        exit $exitCode
    }
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repositoryRoot

Write-Host "Repository: $repositoryRoot"

Invoke-CheckedCommand `
    -Name "Checking Dart formatting" `
    -Command dart -Arguments @('format', '--output=none', '--set-exit-if-changed', '.')

Invoke-CheckedCommand `
    -Name "Running Flutter static analysis" `
    -Command flutter -Arguments @('analyze', '--no-fatal-warnings', '--no-fatal-infos')

Invoke-CheckedCommand `
    -Name "Running full Flutter test suite (serial)" `
    -Command flutter -Arguments @('test', '-j', '1', '--reporter', 'expanded')

Write-Host ""
Write-Host "============================================================"
Write-Host "Verification completed successfully."
Write-Host "============================================================"
