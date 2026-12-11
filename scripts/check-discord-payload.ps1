param([Parameter(Mandatory = $true)][string]$GradleLib, [string]$Java = 'java')
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('bitchord-discord-' + [guid]::NewGuid())
New-Item -ItemType Directory $scratch | Out-Null
try {
    # Compile the production lookup and payload with an offline HTTP fixture;
    # replace the wall clock for the older compiler bundled with local Gradle.
    $source = Get-Content -Raw "$repo/shared/src/commonMain/kotlin/com/music/bitchord/data/discord/DiscordBridge.kt"
    $methods = $source.Substring($source.IndexOf('    fun interface ArtworkCallback'))
    $methods = $methods.Replace('Clock.System.now().toEpochMilliseconds()', 'System.currentTimeMillis()')
    $appID = [regex]::Match($source, 'private const val APPLICATION_ID = "[0-9]+"').Value
    $header = "package com.music.bitchord.data.discord`nimport com.music.bitchord.data.settings.AppSettings`nimport kotlinx.serialization.json.*`nimport kotlinx.coroutines.*`nimport com.music.bitchord.data.http.Http`nobject DiscordBridge {`nprivate val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)`n$appID`n"
    $production = Join-Path $scratch 'DiscordBridge.kt'
    ($header + $methods) | Set-Content -Encoding utf8 $production
    $cp = (Get-ChildItem -LiteralPath $GradleLib -File | Where-Object {
        $_.Extension -eq '.jar' -and $_.Name -match '^(kotlin-stdlib-|kotlinx-serialization-|kotlinx-coroutines-|annotations-)'
    }).FullName -join [IO.Path]::PathSeparator
    $jar = Join-Path $scratch 'checks.jar'
    & $Java -cp "$GradleLib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -classpath $cp -d $jar $production "$PSScriptRoot/discord-payload-verify/AppSettings.kt" "$PSScriptRoot/discord-payload-verify/main.kt" "$PSScriptRoot/discord-payload-verify/Http.kt"
    if ($LASTEXITCODE -ne 0) { throw 'Kotlin compilation failed' }
    & $Java -cp "$jar$([IO.Path]::PathSeparator)$cp" MainKt
    if ($LASTEXITCODE -ne 0) { throw 'Discord payload checks failed' }
} finally {
    $resolved = [IO.Path]::GetFullPath($scratch)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if (!$resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected scratch path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
