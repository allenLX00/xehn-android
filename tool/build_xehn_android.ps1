# Run from any directory. Use PowerShell 7 on Windows or Linux.
# Local testing only. Requires the exact SDKs in XEHN_M5_BUILD_ZH.md.
[CmdletBinding()]
param([switch]$Release, [switch]$Format)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$gui = Join-Path $root 'apps/usque_gui'
function Invoke-Checked([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program failed (exit $LASTEXITCODE). Stop and fix the first error." }
}
foreach ($cmd in @('flutter','dart','rustup','cargo','java','python')) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { throw "Missing tool: $cmd" }
}
$sdk = $env:ANDROID_SDK_ROOT
if ([string]::IsNullOrWhiteSpace($sdk)) { $sdk = $env:ANDROID_HOME }
if ([string]::IsNullOrWhiteSpace($sdk)) { throw 'Set ANDROID_SDK_ROOT (or ANDROID_HOME).' }
$sdk = (Resolve-Path -LiteralPath $sdk).Path
$env:ANDROID_SDK_ROOT = $sdk
foreach ($part in @('platforms/android-36','build-tools/36.0.0','ndk/29.0.14206865','cmake/3.22.1')) {
    if (-not (Test-Path -LiteralPath (Join-Path $sdk $part))) { throw "SDK component missing: $part" }
}
$flutterInfo = & flutter --version --machine
if ($LASTEXITCODE -ne 0) { throw 'Flutter version check failed.' }
$version = ($flutterInfo -join "`n") | ConvertFrom-Json
if ($version.frameworkVersion -ne '3.44.7' -or $version.frameworkRevision -ne '84fc5cbb223bc12f83d65b647ff8a56caf779ffd') {
    throw 'Wrong Flutter SDK; use the pinned 3.44.7 commit from the build guide.'
}
$env:RUSTUP_TOOLCHAIN = '1.97.1'
$env:USQUE_ANDROID_ABI = 'arm64-v8a'
# M6-R7 rename (2026-11-28): the app ships under the upstream package id
# again. It is a different app from the com.xehn.client.m5 XEHN builds
# (those must be uninstalled first; settings do not carry over), and it
# cannot install over upstream's own Usque (different signer).
$env:USQUE_ANDROID_APPLICATION_ID = 'io.github.georgexie2333.usque'
if ($Release) {
    foreach ($name in @('USQUE_ANDROID_KEYSTORE','USQUE_ANDROID_STORE_PASSWORD','USQUE_ANDROID_KEY_ALIAS','USQUE_ANDROID_KEY_PASSWORD')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) { throw "Missing release signing variable: $name" }
    }
    if (-not (Test-Path -LiteralPath $env:USQUE_ANDROID_KEYSTORE)) { throw 'Release keystore file does not exist.' }
}
Push-Location $root
try {
    Invoke-Checked python @('tool/check_openvpn_sources.py')
    foreach ($pattern in @('test_verify_android_apk.py','test_android_symbol_reuse.py','test_check_openvpn_sources.py')) {
        Invoke-Checked python @('-m','unittest','discover','-s','tool','-p',$pattern,'-v')
    }
    Invoke-Checked rustup @('run','1.97.1','cargo','test','-p','usque-core','--locked','vpngate')
    # Child script is the original native Android build helper.
    & ./tool/build_android_rust.ps1 -AbiFilter arm64-v8a -CargoAction clippy
    Push-Location $gui
    try {
        Invoke-Checked flutter @('pub','get','--enforce-lockfile')
        if ($Format) { Invoke-Checked dart @('format','lib','test') }
        Invoke-Checked dart @('format','--output=none','--set-exit-if-changed','lib','test')
        Invoke-Checked flutter @('analyze','--no-pub')
        $tests = @(Get-ChildItem -Path test -Filter 'xehn_*_test.dart' | ForEach-Object { $_.FullName })
        if ($tests.Count -eq 0) { throw 'XEHN test files missing.' }
        Invoke-Checked flutter (@('test','--no-pub') + $tests)
        Invoke-Checked flutter @('test','--no-pub','--exclude-tags','golden')
        Invoke-Checked flutter @('build','apk','--debug','--config-only','--no-pub','--target-platform','android-arm64')
        Push-Location android
        try {
            $gradle = if ($IsWindows) { '.\gradlew.bat' } else { './gradlew' }
            Invoke-Checked $gradle @('--no-daemon',':app:ktlintCheck')
            Invoke-Checked $gradle @('--no-daemon',':app:testDebugUnitTest',':app:lintDebug')
        } finally { Pop-Location }
        Invoke-Checked flutter @('build','apk','--debug','--no-pub','--target-platform','android-arm64')
        $apk = Join-Path $gui 'build/app/outputs/flutter-apk/app-debug.apk'
        if (-not (Test-Path $apk)) { throw 'Debug APK not found.' }
        Get-FileHash -LiteralPath $apk -Algorithm SHA256
        if ($Release) {
            Invoke-Checked flutter @('build','apk','--release','--no-pub','--split-per-abi','--target-platform','android-arm64','--split-debug-info=build/symbols/xehn-m5')
            $apk = Join-Path $gui 'build/app/outputs/flutter-apk/app-arm64-v8a-release.apk'
            $tools = Join-Path $sdk 'build-tools/36.0.0'
            $suffix = if ($IsWindows) { '.exe' } else { '' }
            $signSuffix = if ($IsWindows) { '.bat' } else { '' }
            Invoke-Checked python @((Join-Path $root 'tool/verify_android_apk.py'),'--apk',$apk,'--abis','arm64-v8a','--version-code','31002','--aapt2',(Join-Path $tools "aapt2$suffix"),'--zipalign',(Join-Path $tools "zipalign$suffix"))
            Invoke-Checked (Join-Path $tools "apksigner$signSuffix") @('verify','--verbose','--print-certs',$apk)
            Get-FileHash -LiteralPath $apk -Algorithm SHA256
        }
        Write-Host "Build pipeline completed: $apk. Device acceptance is still required."
    } finally { Pop-Location }
} finally { Pop-Location }
