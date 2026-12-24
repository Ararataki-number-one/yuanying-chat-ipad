[CmdletBinding()]
param([string]$NdkRoot, [switch]$IncludeSwift, [switch]$Test)

$ErrorActionPreference = 'Stop'
Push-Location "$PSScriptRoot/.."
try {
    . "$PSScriptRoot/windows-env.ps1" -NdkRoot $NdkRoot
    $target = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'target' }
    $abiTargets = [ordered]@{
        'arm64-v8a' = @('aarch64-linux-android', 'AArch64')
        'x86_64'    = @('x86_64-linux-android', 'Advanced Micro Devices X86-64')
    }

    function Invoke-CoreCargo {
        & cargo @args
        if ($LASTEXITCODE -ne 0) { throw "cargo failed ($LASTEXITCODE): $args" }
    }

    function Test-PocketElf([string]$File, [string]$Machine) {
        $headers = & "$NdkBin/llvm-readelf.exe" --wide --file-header --program-headers $File
        if ($LASTEXITCODE -ne 0 -or !($headers -match 'Magic:\s+7f 45 4c 46 02 01') -or
            !($headers -match 'Type:\s+DYN\b') -or !($headers -match "Machine:\s+$Machine\s*$")) {
            throw "Expected a little-endian ELF64 shared library for $Machine in $File"
        }
        $segments = @($headers | Where-Object { $_ -match '^\s*LOAD\s' })
        if (!$segments.Count) { throw "No PT_LOAD in $File" }
        foreach ($segment in $segments) {
            $fields = $segment.Trim() -split '\s+'
            if ($fields[-1] -ne '0x4000' -or
                ([Convert]::ToUInt64($fields[1], 16) % 16384) -ne ([Convert]::ToUInt64($fields[2], 16) % 16384)) {
                throw "Invalid PT_LOAD alignment in $File - $segment"
            }
        }
        $names = & "$NdkBin/llvm-nm.exe" --dynamic --defined-only --just-symbol-name $File
        if ($LASTEXITCODE) { throw "Could not read exports in $File" }
        $expectedApi = @(
            'compile_injection_script', 'compile_webkit_content_rules', 'cookies_json_to_netscape',
            'cookies_netscape_to_json', 'default_subscription_name', 'evaluate_self_check',
            'extract_single_subscription_url', 'fetch_subscription', 'generate_random_profile',
            'generate_totp', 'normalize_subscription_url', 'open_environment_bundle',
            'parse_clash_yaml', 'seal_environment_bundle', 'should_block_request',
            'core_version', 'memory_upsert_item', 'memory_search', 'memory_delete_item',
            'memory_stats', 'vault_origin_matches', 'classify_node_region',
            'rank_proxy_candidates', 'evaluate_dns_leak_risk', 'sanitize_diagnostic_text',
            'plan_download_ranges', 'plan_zip_reuse', 'sha256_file_hex',
            'parse_set_cookie_header', 'filter_cookies_for_url', 'merge_cookie_sets'
        ) | ForEach-Object { "uniffi_pocket_core_fn_func_$_" }
        $expectedJni = @(
            'Version', 'CleanSubscriptionUrl', 'ExtractSubscriptionUrls', 'ParseSubscriptionPayload',
            'CompileFingerprint', 'EvaluateFingerprintSelfCheck', 'SealBundleV2', 'OpenBundleV2',
            'GenerateTotp', 'CheckAdblockUrl', 'MemoryUpsert', 'MemorySearch',
            'MemoryDelete', 'MemoryStats', 'VaultOriginMatches', 'ClassifyRegion',
            'RankProxyCandidates', 'EvaluateDnsLeak', 'SanitizeDiagnostic',
            'PlanDownloadRanges', 'PlanZipReuse', 'FilterCookiesForUrl', 'MergeCookies'
        ) | ForEach-Object { "Java_local_pocketchat_PocketRustCore_native$_" }
        $api = @($names -cmatch '^uniffi_pocket_core_fn_func_' | Sort-Object)
        $jni = @($names -cmatch '^Java_local_pocketchat_PocketRustCore_native')
        if ($api.Count -ne 31 -or (Compare-Object $expectedApi $api -CaseSensitive)) {
            throw "Unexpected UniFFI exports in $File"
        }
        if ($jni.Count -ne 23 -or (Compare-Object $expectedJni $jni -CaseSensitive)) {
            throw "Unexpected JNI exports in $File"
        }
        Write-Host "$Machine ELF64 DYN, $($segments.Count) PT_LOAD x 0x4000, $($api.Count) UniFFI + $($jni.Count) JNI, $((Get-Item $File).Length) bytes"
        return $api
    }

    if ($Test) { Invoke-CoreCargo test --locked }
    $staged = @{}
    foreach ($abi in $abiTargets.Keys) {
        $triple, $machine = $abiTargets[$abi]
        Invoke-CoreCargo build --locked --release --target $triple
        $file = "$target/$triple/release/libpocket_core.so"
        $symbols = Test-PocketElf $file $machine
        if ($abi -eq 'arm64-v8a') { $exports = $symbols }
        elseif (Compare-Object $exports $symbols) { throw 'UniFFI exports differ by ABI' }
        $staged[$abi] = $file
    }

    Invoke-CoreCargo build --locked -p uniffi-bindgen
    $languages = @('kotlin')
    if ($IncludeSwift) { $languages += 'swift' }
    foreach ($language in $languages) {
        & "$target/debug/uniffi-bindgen.exe" generate --config uniffi.toml --no-format --language $language --out-dir "bindings/$language" $staged['arm64-v8a']
        if ($LASTEXITCODE) { throw "UniFFI generation failed for $language" }
    }
    $files = @('bindings/kotlin/com/pocketchat/core/pocket_core.kt')
    if ($IncludeSwift) {
        $swift = 'bindings/swift/PocketCore.swift'
        $files += @($swift, 'bindings/swift/PocketCoreFFI.h')
        $map = Get-Content -Raw -LiteralPath 'bindings/swift/PocketCoreFFI.modulemap'
        if ($map -notmatch 'module PocketCoreFFI' -or $map -notmatch 'header "PocketCoreFFI.h"') {
            throw 'Invalid Swift module map'
        }
    }
    foreach ($file in $files) {
        # Drop upstream issue links in comments and template trailing whitespace.
        $path = (Resolve-Path -LiteralPath $file).Path
        $source = [IO.File]::ReadAllText($path) -replace '(?m)^// See https:[^\n]*\n', ''
        $source = ($source -replace '(?m)[ \t]+(?=\r?$)', '').TrimEnd() + [char]10
        [IO.File]::WriteAllText($path, $source)
        foreach ($symbol in $exports) {
            if (!$source -or !$source.Contains($symbol)) { throw "Missing $symbol in $file" }
        }
    }
    foreach ($abi in $abiTargets.Keys) {
        $dest = New-Item -ItemType Directory -Path "dist/android/$abi" -Force
        Copy-Item -LiteralPath $staged[$abi] -Destination $dest.FullName -Force
        Get-FileHash -LiteralPath "$dest/libpocket_core.so" -Algorithm SHA256
    }
} finally {
    Pop-Location
}
