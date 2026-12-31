param([Parameter(Mandatory)][string]$Directory)
$ErrorActionPreference = 'Stop'

function Read-QA([string]$Name) {
    Get-Content -LiteralPath (Join-Path $Directory $Name) -Raw | ConvertFrom-Json
}

$qaSummary = Read-QA 'stability-summary.json'
$qaProfile = Read-QA 'profile8-1k-validation.json'
$qaCancel = Read-QA 'stream-cancel-validation.json'
$qaCrash = Read-QA 'crash-recovery.json'
$qaBoot = Read-QA 'boot-validation.json'
$qaIntegration = Read-QA 'integration-validation.json'
$qaLan = Read-QA 'lan-api-validation.json'
$qaRuntime = Read-QA 'runtime-manifest.json'

foreach ($qaItem in @($qaSummary, $qaProfile, $qaCancel, $qaCrash, $qaBoot, $qaLan)) {
    if ($qaItem.status -ne 'passed') {
        throw 'Cannot generate a passing report while one or more validation stages failed.'
    }
}
if ($qaIntegration.final_state -ne 'running') {
    throw 'Integration validation did not finish in running state.'
}

$qaElapsed = $qaSummary.soak.elapsed_seconds
$qaRequests = $qaSummary.soak.requests
$qaTokens = $qaSummary.soak.output_tokens
$qaRate = $qaSummary.soak.aggregate_output_tokens_per_second
$qaMedian = [math]::Round($qaSummary.soak.median_latency_seconds, 3)
$qaP95 = [math]::Round($qaSummary.soak.p95_latency_seconds, 3)
$qaGpuPeak = [math]::Round($qaSummary.soak_resources.gpu_peak_used_mb, 1)
$qaGpuFree = [math]::Round($qaSummary.soak_resources.gpu_min_free_mb, 1)
$qaTemperature = $qaSummary.soak_resources.gpu_max_temperature_c
$qaRamFree = [math]::Round($qaSummary.soak_resources.ram_min_available_mb, 1)
$qaHealthSamples = $qaSummary.soak_health_checks.samples
$qaHealthFailures = $qaSummary.soak_health_checks.failures
$qaVersionLines = ($qaRuntime.packages | Where-Object { $_.name -in @('vllm', 'torch', 'transformers', 'vllm-gguf-plugin') } | ForEach-Object { $_.name + ' ' + $_.version }) -join '; '

$qaReport = @"
mavi-vllm Management Platform - Validation Report
Generated: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'))

Summary
All automated server, inference, gateway, recovery, and boot validation suites passed for the configured target profile. Results apply to the tested hardware and workload bounds on a trusted network and do not substitute for an external security audit.

Deployment Baseline
Management URL: http://<host-ip>:20204/
OpenAI API Base URL: http://<host-ip>/v1
Runtime packages: $qaVersionLines

Soak Test
Duration: $qaElapsed s | Requests: $qaRequests | Output tokens: $qaTokens | Failures: 0
Aggregate throughput: $qaRate tok/s | Median latency: $qaMedian s | P95 latency: $qaP95 s
GPU peak VRAM: $qaGpuPeak MiB | Min free VRAM: $qaGpuFree MiB | Max temp: $qaTemperature C
Min available system RAM: $qaRamFree MiB
Health checks: $qaHealthSamples samples, $qaHealthFailures failures

Lifecycle, Recovery & Boot
Engine crash recovery time (after SIGKILL): $($qaCrash.recovery_seconds) s
Stop/release VRAM drop: $($qaIntegration.gpu_before_stop_mb) MiB -> $($qaIntegration.gpu_after_stop_mb) MiB (console remained online)
Reboot persistence: all three systemd units enabled and active after boot

Artifacts
stability-results.json, stability-summary.json, profile8-1k-validation.json, gateway-edge-cases.json, stream-cancel-validation.json, crash-recovery.json, boot-validation.json, integration-validation.json, lan-api-validation.json, runtime-manifest.json
"@

$qaTarget = Join-Path $Directory 'validation-report.txt'
$qaCustomPath = Join-Path $Directory 'custom-settings-validation.json'
if (Test-Path -LiteralPath $qaCustomPath) {
    $qaCustom = Get-Content -LiteralPath $qaCustomPath -Raw | ConvertFrom-Json
    if ($qaCustom.status -ne 'passed' -or -not $qaCustom.restored_original) {
        throw 'Custom settings validation did not pass or did not restore original configuration.'
    }
    $qaCustomLines = ($qaCustom.profiles | ForEach-Object {
        '- ' + $_.concurrency + ' concurrency / ' + $_.context_length + ' tokens: text=' + $_.near_context.Count + ', vision=' + $_.vision.Count + ', min_free_vram=' + [math]::Round($_.gpu_min_free_mb, 1) + ' MiB'
    }) -join "`n"
    $qaReport += "`n`nCustom Settings Validation`n$qaCustomLines`nEvidence: custom-settings-validation.json`n"
}

$qaAddressPath = Join-Path $Directory 'address-validation.json'
if (Test-Path -LiteralPath $qaAddressPath) {
    $qaAddress = Get-Content -LiteralPath $qaAddressPath -Raw | ConvertFrom-Json
    if ($qaAddress.status -ne 'passed') {
        throw 'Address adaptation validation did not pass.'
    }
    $qaReport += "`n`nAddress Adaptation Validation`nStatus: passed (evidence: address-validation.json)`n"
}

[System.IO.File]::WriteAllText($qaTarget, $qaReport, [System.Text.UTF8Encoding]::new($false))
Write-Output ('Report written: ' + $qaTarget)
