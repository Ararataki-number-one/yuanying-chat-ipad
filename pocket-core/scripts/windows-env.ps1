# Dot-source for 'cargo test' on a rustup Windows GNU host.
param([string]$NdkRoot)

if (!(Get-Command rustc.exe -ErrorAction SilentlyContinue) -and (Test-Path "$HOME/.cargo/bin/rustc.exe")) {
    $env:PATH = "$HOME/.cargo/bin;$env:PATH"
}

if (-not $NdkRoot) {
    $candidates = @($env:ANDROID_NDK_HOME, $env:ANDROID_NDK_ROOT)
    foreach ($sdk in @($env:ANDROID_SDK_ROOT, $env:ANDROID_HOME, "$env:LOCALAPPDATA/Android/Sdk",
                    "$HOME/Documents/Codex/2026-09-29/new-chat/work/pocketchat-arm64-toolchain/sdk")) {
        if ($sdk) { $candidates += "$sdk/ndk/27.2.12479018" }
    }
    $NdkRoot = $candidates | Where-Object {
        $_ -and (Test-Path -LiteralPath "$_/toolchains/llvm/prebuilt/windows-x86_64/bin/clang.exe")
    } | Select-Object -First 1
}
if (-not $NdkRoot) { throw 'Set ANDROID_NDK_HOME or pass -NdkRoot <NDK directory>.' }
$NdkBin = (Resolve-Path -LiteralPath "$NdkRoot/toolchains/llvm/prebuilt/windows-x86_64/bin" -ErrorAction Stop).Path
$env:PATH = "$NdkBin;$env:PATH"
foreach ($arch in @('aarch64', 'x86_64')) {
    $triple = "$arch-linux-android"
    $key = $triple.Replace('-', '_')
    $linker = "$NdkBin/$($triple)26-clang.cmd"
    if (!(Test-Path -LiteralPath $linker)) { throw "Missing NDK linker $linker" }
    Set-Item "Env:CARGO_TARGET_$($key.ToUpperInvariant())_LINKER" $linker
    Set-Item "Env:CC_$key" "$NdkBin/clang.exe"
    Set-Item "Env:AR_$key" "$NdkBin/llvm-ar.exe"
    Set-Item "Env:CFLAGS_$key" "--target=$($triple)26"
}

if ((rustc -vV) -match '^host: x86_64-pc-windows-gnu') {
    # Build scripts and procedural macros use the host target even in a cross build.
    # rustup's GNU dlltool requires an external assembler. LLVM's is self-contained.
    $hostDir = (New-Item -ItemType Directory -Force "$PSScriptRoot/../target/host-tools").FullName
    $dll = "$NdkBin/llvm-dlltool.exe"
    if (!(Test-Path "$hostDir/dlltool.exe") -or
        (Get-FileHash "$hostDir/dlltool.exe").Hash -ne (Get-FileHash $dll).Hash) {
        Copy-Item -LiteralPath $dll -Destination "$hostDir/dlltool.exe" -Force
    }
    $env:PATH = "$hostDir;$env:PATH"
    $env:CARGO_TARGET_X86_64_PC_WINDOWS_GNU_RUSTFLAGS = '-C linker=rust-lld.exe -C linker-flavor=ld.lld'
    # rustup ships the GNU runtime but no C headers. When GCC isn't installed,
    # compile bundled SQLite with NDK Clang and a MinGW-w64 header tree.
    if (!$env:CC_x86_64_pc_windows_gnu -and !(Get-Command gcc.exe -ErrorAction SilentlyContinue)) {
        $include = if ($env:MINGW64_INCLUDE) { $env:MINGW64_INCLUDE } else { "$hostDir/msys2/mingw64/include" }
        if (Test-Path -LiteralPath "$include/_mingw.h") {
            $env:CC_x86_64_pc_windows_gnu = "$NdkBin/clang.exe"
            $env:AR_x86_64_pc_windows_gnu = "$NdkBin/llvm-ar.exe"
            $env:CC_SHELL_ESCAPED_FLAGS = '1'
            $env:CFLAGS_x86_64_pc_windows_gnu = '--target=x86_64-w64-windows-gnu -isystem "' + $include.Replace('\', '/') + '"'
        } else {
            Write-Warning 'Host SQLite needs MinGW headers. Run scripts/install-windows-headers.ps1 or set MINGW64_INCLUDE, then dot-source this script again.'
        }
    }
}
