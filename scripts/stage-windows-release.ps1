param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [Parameter(Mandatory = $true)]
    [ValidateSet("x64", "arm64")]
    [string]$Arch,

    [string]$OutDir = "dist",
    [switch]$SkipBuild,
    [switch]$CreateZip
)

$ErrorActionPreference = "Stop"

$expectedMachine = if ($Arch -eq "x64") { 0x8664 } else { 0xaa64 }

if (-not $SkipBuild) {
    Write-Host "==> Inspecting Swift Windows static SDK libraries (informational)..."
    if ($env:SDKROOT) {
        $staticDir = Join-Path $env:SDKROOT "usr\lib\swift_static\windows"
        if (Test-Path $staticDir) {
            Get-ChildItem $staticDir -File | Select-Object -First 40 Name, Length | Format-Table -AutoSize
        }
    }

    Write-Host "==> Building release chamois and chamoisc..."
    swift build -c release --product chamois -Xswiftc -gnone
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    swift build -c release --product chamoisc -Xswiftc -gnone
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

$binDir = (swift build -c release --product chamois -Xswiftc -gnone --show-bin-path).Trim()
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$stageName = "chamois-v$Version-win32-$Arch"
$stage = Join-Path $OutDir $stageName
$stageBin = Join-Path $stage "bin"
$stageInc = Join-Path $stage "include"

if (Test-Path $stage) {
    Remove-Item -Recurse -Force $stage
}
New-Item -ItemType Directory -Force -Path $stageBin, $stageInc | Out-Null

$chamoisExe = Join-Path $stageBin "chamois.exe"
$chamoiscExe = Join-Path $stageBin "chamoisc.exe"

Copy-Item (Join-Path $binDir "chamois.exe") $chamoisExe
Copy-Item (Join-Path $binDir "chamoisc.exe") $chamoiscExe

$beforeSize = (Get-Item $chamoisExe).Length
llvm-strip $chamoisExe $chamoiscExe
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$afterSize = (Get-Item $chamoisExe).Length
Write-Host ("chamois.exe size: {0:N0} B -> {1:N0} B after llvm-strip" -f $beforeSize, $afterSize)

# Verify PE machine type matches expected architecture.
foreach ($exePath in @($chamoisExe, $chamoiscExe)) {
    $bytes = [System.IO.File]::ReadAllBytes($exePath)
    $peOffset = [System.BitConverter]::ToUInt32($bytes, 0x3c)
    $sig = [System.Text.Encoding]::ASCII.GetString($bytes, $peOffset, 4)
    if ($sig -ne "PE`0`0") { throw "$exePath is not a PE executable" }
    $machine = [System.BitConverter]::ToUInt16($bytes, $peOffset + 4)
    if ($machine -ne $expectedMachine) {
        throw ("{0} has PE machine 0x{1:x}, expected 0x{2:x}" -f $exePath, $machine, $expectedMachine)
    }
}

# Collect all non-system runtime DLLs transitively imported by chamois.exe and chamoisc.exe
# so the staged archive runs on clean Windows machines without a Swift toolchain installed.
$winRoot = [System.IO.Path]::GetFullPath($env:SystemRoot).TrimEnd('\') + '\'
$searchDirs = New-Object System.Collections.Generic.List[string]
$searchDirs.Add($binDir)
foreach ($p in ($env:PATH -split ';')) {
    $trimmed = $p.Trim().Trim('"')
    if (-not $trimmed) { continue }
    if (Test-Path $trimmed) {
        $full = [System.IO.Path]::GetFullPath($trimmed).TrimEnd('\') + '\'
        if (-not $full.StartsWith($winRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            $searchDirs.Add($trimmed)
        }
    }
}
if ($env:SDKROOT) {
    $sdkBin = Join-Path $env:SDKROOT "usr\bin"
    if (Test-Path $sdkBin) { $searchDirs.Add($sdkBin) }
}

function Get-PeImports([string]$BinaryPath) {
    $out = & llvm-readobj --coff-imports $BinaryPath 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw "llvm-readobj --coff-imports failed for $BinaryPath"
    }
    $dlls = New-Object System.Collections.Generic.List[string]
    foreach ($line in $out) {
        if ($line -match '^\s*Name:\s*([^\s]+\.dll)\s*$') {
            $dlls.Add($Matches[1])
        }
    }
    return $dlls
}

$visited = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$queue = New-Object 'System.Collections.Generic.Queue[string]'
$queue.Enqueue($chamoisExe)
$queue.Enqueue($chamoiscExe)

$bundledDlls = New-Object System.Collections.Generic.List[string]
$systemOnlyDlls = New-Object System.Collections.Generic.List[string]

while ($queue.Count -gt 0) {
    $cur = $queue.Dequeue()
    foreach ($dll in (Get-PeImports $cur)) {
        if (-not $visited.Add($dll)) { continue }
        if ($dll -match '^(api-ms-win-|ext-ms-win-)') { continue }

        # If the DLL exists in Windows\System32, treat it as an OS library and do not bundle it.
        $sysPath = Join-Path (Join-Path $env:SystemRoot "System32") $dll
        if (Test-Path $sysPath) {
            $systemOnlyDlls.Add($dll)
            continue
        }

        $found = $null
        foreach ($dir in $searchDirs) {
            $cand = Join-Path $dir $dll
            if (Test-Path $cand) {
                $found = $cand
                break
            }
        }
        if ($found) {
            $dst = Join-Path $stageBin $dll
            Copy-Item $found $dst -Force
            $bundledDlls.Add($dll)
            $queue.Enqueue($dst)
        } else {
            Write-Warning "Could not locate imported DLL '$dll' outside System32"
        }
    }
}

Write-Host ("System DLLs ({0}): {1}" -f $systemOnlyDlls.Count, (($systemOnlyDlls | Sort-Object) -join ", "))
Write-Host ("Bundled runtime DLLs ({0}): {1}" -f $bundledDlls.Count, (($bundledDlls | Sort-Object) -join ", "))
$totalBinBytes = (Get-ChildItem $stageBin -File | Measure-Object -Property Length -Sum).Sum
Write-Host ("Total staged bin/ size: {0:N0} B ({1:N2} MiB)" -f $totalBinBytes, ($totalBinBytes / 1MB))

Copy-Item "Sources/CChamoisABI/include/*.h" $stageInc
Copy-Item "LICENSE", "README.md" $stage

# Smoke-test under a clean Windows PATH (no Swift toolchain on PATH) to confirm zero-toolchain execution.
Write-Host "==> Verifying staged chamois.exe with clean Windows-only PATH..."
$savedPath = $env:PATH
try {
    $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
    $ver = (& $chamoisExe --version).Trim()
    if ($LASTEXITCODE -ne 0) { throw "chamois --version failed under clean PATH ($LASTEXITCODE)" }
    Write-Host "Clean PATH version: $ver"

    $tsOut = (& $chamoisExe -e 'const xs: number[] = [1, 2, 3]; console.log(xs.reduce((a, b) => a + b, 0))' --ts).Trim()
    if ($LASTEXITCODE -ne 0 -or $tsOut -ne "6") { throw "Clean PATH TS eval failed: '$tsOut' ($LASTEXITCODE)" }

    $intlOut = (& $chamoisExe -e 'console.log(new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" }).format(1234.5))').Trim()
    if ($LASTEXITCODE -ne 0 -or $intlOut -ne '$1,234.50') { throw "Clean PATH Intl eval failed: '$intlOut' ($LASTEXITCODE)" }

    $shaOut = (& $chamoisExe -e '(async () => { const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode("chamois")); console.log(new Uint8Array(d).length); })()').Trim()
    if ($LASTEXITCODE -ne 0 -or $shaOut -ne "32") { throw "Clean PATH crypto.subtle failed: '$shaOut' ($LASTEXITCODE)" }

    $tmpClean = Join-Path $env:RUNNER_TEMP ("chamois-clean-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmpClean | Out-Null
    try {
        $src = Join-Path $tmpClean "app.ts"
        $bc = Join-Path $tmpClean "app.chbc"
        Set-Content -Path $src -NoNewline -Value "const sq = (n: number): number => n * n;`nconsole.log(sq(7));`n"
        & $chamoiscExe $src -o $bc --ts
        if ($LASTEXITCODE -ne 0) { throw "Clean PATH chamoisc failed ($LASTEXITCODE)" }
        $bcOut = (& $chamoisExe $bc).Trim()
        if ($LASTEXITCODE -ne 0 -or $bcOut -ne "49") { throw "Clean PATH .chbc run failed: '$bcOut' ($LASTEXITCODE)" }
    } finally {
        Remove-Item -Recurse -Force $tmpClean -ErrorAction SilentlyContinue
    }
} finally {
    $env:PATH = $savedPath
}

# Smoke-test C11 AOT and standalone PE bundling with full PATH (Clang available).
Write-Host "==> Verifying C11 AOT and standalone PE bundling with Clang on PATH..."
$aotOut = (& $chamoisExe -e 'function sum(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i; return s; } console.log(sum(100))' --ts --aot).Trim()
if ($LASTEXITCODE -ne 0 -or $aotOut -ne "4950") { throw "AOT smoke test failed: '$aotOut' ($LASTEXITCODE)" }

$tmpAot = Join-Path $env:RUNNER_TEMP ("chamois-aot-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpAot | Out-Null
try {
    $appTs = Join-Path $tmpAot "app.ts"
    $appExe = Join-Path $tmpAot "app.exe"
    Set-Content -Path $appTs -NoNewline -Value "function sq(n: number): number { let s = 0; for (let i = 1; i <= n; i++) s += i * i; return s; }`nconsole.log(sq(20));`n"
    & $chamoisExe build $appTs -o $appExe --aot
    if ($LASTEXITCODE -ne 0) { throw "standalone PE build failed ($LASTEXITCODE)" }
    $binOut = (& $appExe).Trim()
    if ($LASTEXITCODE -ne 0 -or $binOut -ne "2870") { throw "standalone PE exe failed: '$binOut' ($LASTEXITCODE)" }
} finally {
    Remove-Item -Recurse -Force $tmpAot -ErrorAction SilentlyContinue
}

if ($CreateZip) {
    $zipPath = Join-Path $OutDir "$stageName.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    Compress-Archive -Path $stage -DestinationPath $zipPath -Force
    $zipSize = (Get-Item $zipPath).Length
    Write-Host ("Created {0} ({1:N0} B / {2:N2} MiB)" -f $zipPath, $zipSize, ($zipSize / 1MB))
}
