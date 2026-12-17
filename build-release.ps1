[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-Native([string]$File, [string[]]$Arguments) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Command failed with exit code ${LASTEXITCODE}: $File $($Arguments -join ' ')"
    }
}

$repo = $PSScriptRoot
$buildDir = Join-Path $repo 'build'
$releaseDir = Join-Path $buildDir 'release'
$version = [regex]::Match((Get-Content -LiteralPath (Join-Path $repo 'Cargo.toml') -Raw),
    '(?ms)^\[package\]\r?\n(?:(?!^\[).)*?^version\s*=\s*"([0-9A-Za-z.+-]+)"').Groups[1].Value
$toolchain = [regex]::Match((Get-Content -LiteralPath (Join-Path $repo 'rust-toolchain.toml') -Raw),
    '(?m)^channel\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"').Groups[1].Value
if (-not $version -or -not $toolchain) { throw 'Could not read the package version or pinned Rust toolchain.' }

$windowsTarget = 'x86_64-pc-windows-msvc'
$linuxTarget = 'x86_64-unknown-linux-musl'
$archiveVersion = $version -replace '[^0-9A-Za-z]+', '_'
$archiveName = "v8_runner_v$archiveVersion.zip"
$image = "v8-runner-release-musl:rust-$toolchain"
$stage = Join-Path $buildDir ('.v8-runner-release-' + [guid]::NewGuid().ToString('N'))
$package = Join-Path $stage 'package'
$stagedRelease = Join-Path $stage 'release'
$previousRelease = Join-Path $stage 'previous-release'

New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
$buildLock = [IO.File]::Open((Join-Path $buildDir '.v8-runner-release.lock'),
    [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
Push-Location -LiteralPath $repo
try {
    if ((Invoke-Native 'docker' @('info', '--format', '{{.OSType}}')) -ne 'linux') {
        throw 'Docker must be running in Linux container mode.'
    }
    Write-Host 'Building Windows x64...'
    Invoke-Native 'rustup' @('target', 'add', '--toolchain', $toolchain, $windowsTarget)
    Invoke-Native 'cargo' @('build', '--release', '--locked', '--bin', 'v8-runner',
        '--target', $windowsTarget, '--target-dir', (Join-Path $repo 'target'))
    $windowsBinary = Join-Path $repo "target/$windowsTarget/release/v8-runner.exe"
    if ((Invoke-Native $windowsBinary @('--version')) -ne "v8-runner $version") {
        throw "Unexpected Windows binary version, expected $version."
    }

    Write-Host 'Building Linux x64 (static musl)...'
    @"
FROM rust:$toolchain
RUN apt-get update && apt-get install -y --no-install-recommends musl-tools zip && rm -rf /var/lib/apt/lists/*
RUN rustup target add $linuxTarget
"@ | docker build --platform linux/amd64 --tag $image -
    if ($LASTEXITCODE -ne 0) { throw 'Could not build the Linux Docker builder image.' }

    $linuxBinaryInContainer = "/workspace/target/$linuxTarget/release/v8-runner"
    Invoke-Native 'docker' @('run', '--rm', '--platform', 'linux/amd64',
        '--mount', "type=bind,source=$repo,target=/workspace",
        '--mount', 'type=volume,source=v8-runner-release-cargo,target=/usr/local/cargo/registry',
        '--workdir', '/workspace', $image, 'cargo', 'build', '--release', '--locked',
        '--bin', 'v8-runner', '--target', $linuxTarget, '--target-dir', '/workspace/target')
    $linuxVersion = Invoke-Native 'docker' @('run', '--rm', '--platform', 'linux/amd64',
        '--mount', "type=bind,source=$repo,target=/workspace,readonly", $image, $linuxBinaryInContainer, '--version')
    if ($linuxVersion -ne "v8-runner $version") { throw "Unexpected Linux binary version, expected $version." }

    $binaryPaths = @('windows/v8-runner.exe', 'linux/musl/v8-runner')
    New-Item -ItemType Directory -Force -Path (Join-Path $package 'windows'), (Join-Path $package 'linux/musl') | Out-Null
    Copy-Item -LiteralPath $windowsBinary -Destination (Join-Path $package $binaryPaths[0])
    Copy-Item -LiteralPath (Join-Path $repo "target/$linuxTarget/release/v8-runner") -Destination (Join-Path $package $binaryPaths[1])
    Copy-Item -LiteralPath 'README.md', 'LICENSE', 'FORK_NOTICE.md' -Destination $package
    foreach ($path in $binaryPaths) {
        $binary = Join-Path $package $path
        $hash = (Get-FileHash -LiteralPath $binary -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $([IO.Path]::GetFileName($binary))" | Set-Content -LiteralPath "$binary.sha256" -Encoding ascii
    }

    # Package on a Linux filesystem so the ZIP preserves the executable bit.
    Invoke-Native 'docker' @('run', '--rm', '--platform', 'linux/amd64',
        '--mount', "type=bind,source=$stage,target=/stage", $image, 'sh', '-ec',
        'cp -R /stage/package /tmp/package; cd /tmp/package; chmod 755 linux/musl/v8-runner; zip -qr /stage/release.zip .')

    New-Item -ItemType Directory -Path $stagedRelease | Out-Null
    if (Test-Path -LiteralPath $releaseDir -PathType Container) {
        Get-ChildItem -LiteralPath $releaseDir -Force | Copy-Item -Destination $stagedRelease -Recurse -Force
    }
    foreach ($path in $binaryPaths) {
        $destination = Join-Path $stagedRelease $path
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
        Copy-Item -LiteralPath (Join-Path $package $path) -Destination $destination
        Copy-Item -LiteralPath (Join-Path $package "$path.sha256") -Destination "$destination.sha256"
    }
    Move-Item -LiteralPath (Join-Path $stage 'release.zip') -Destination (Join-Path $stagedRelease $archiveName) -Force
    if (Test-Path -LiteralPath $releaseDir) {
        Move-Item -LiteralPath $releaseDir -Destination $previousRelease
    }
    try {
        Move-Item -LiteralPath $stagedRelease -Destination $releaseDir
    } catch {
        if (Test-Path -LiteralPath $previousRelease) {
            Move-Item -LiteralPath $previousRelease -Destination $releaseDir
        }
        throw
    }
    Write-Host "Created: $(Join-Path $releaseDir $archiveName)"
} finally {
    Pop-Location
    $buildLock.Dispose()
    $resolvedStage = [IO.Path]::GetFullPath($stage)
    if ((Test-Path -LiteralPath $stage) -and
        ((Test-Path -LiteralPath $releaseDir) -or -not (Test-Path -LiteralPath $previousRelease))) {
        $parent = [IO.Path]::GetDirectoryName($resolvedStage)
        if ($parent -ne [IO.Path]::GetFullPath($buildDir) -or
            [IO.Path]::GetFileName($resolvedStage) -notmatch '^\.v8-runner-release-[0-9a-f]{32}$') {
            throw 'Unsafe release staging path.'
        }
        Remove-Item -LiteralPath $resolvedStage -Recurse -Force
    }
}
