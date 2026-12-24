# Optional header-only sysroot for Windows GNU hosts with NDK Clang but no GCC.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$cache = New-Item -ItemType Directory -Force "$PSScriptRoot/../target/host-tools/msys2"
$packages = [ordered]@{
    headers = '16a50c456cd3e05db746e32c2c26cd417292a69e469087de30aa52b4143873f8'
    winpthreads = '59bbbc9e0bdf317a24471f635ca101beacacf906716bacc1743f3630d33c5c3b'
}
foreach ($name in $packages.Keys) {
    $archive = Join-Path $cache.FullName "$name.tar.zst"
    if (!(Test-Path -LiteralPath $archive)) {
        $file = "mingw-w64-x86_64-$name-14.0.0.r777.g38da246f8-2-any.pkg.tar.zst"
        Invoke-WebRequest -UseBasicParsing -Uri "https://repo.msys2.org/mingw/mingw64/$file" -OutFile $archive
    }
    if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $packages[$name]) {
        throw "Invalid MSYS2 package checksum for $archive"
    }
    & tar.exe -xf $archive -C $cache.FullName mingw64/include
    if ($LASTEXITCODE) { throw "Failed to extract $archive. Use tar with zstd support." }
}
Write-Host "Installed MinGW-w64 C headers in $($cache.FullName)/mingw64/include"
