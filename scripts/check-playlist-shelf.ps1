param(
    [Parameter(Mandatory = $true)][string]$GradleLib,
    [string]$Java = 'java'
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('bitchord-playlist-' + [guid]::NewGuid())
New-Item -ItemType Directory $scratch | Out-Null
try {
    # Only the unrelated search preference is stubbed; compile the actual
    # production parser/models and exercise synthetic playlist responses.
    $stub = Join-Path $scratch 'AppSettings.kt'
    'package com.music.bitchord.data.settings; object AppSettings { object convertVideoToAudio { val value = false } }' |
        Set-Content -Encoding utf8 $stub
    $cp = (Get-ChildItem -LiteralPath $GradleLib -File | Where-Object {
        $_.Extension -eq '.jar' -and $_.Name -match '^(kotlin-stdlib-|kotlinx-serialization-|annotations-)'
    }).FullName -join [IO.Path]::PathSeparator
    $jar = Join-Path $scratch 'checks.jar'
    & $Java -cp "$GradleLib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -classpath $cp -d $jar `
        "$repo/shared/src/commonMain/kotlin/com/music/bitchord/data/model/Models.kt" `
        "$repo/shared/src/commonMain/kotlin/com/music/bitchord/data/innertube/InnertubeParser.kt" `
        "$PSScriptRoot/playlist-shelf-verify/main.kt" $stub
    if ($LASTEXITCODE -ne 0) { throw 'Kotlin compilation failed' }
    & $Java -cp "$jar$([IO.Path]::PathSeparator)$cp" MainKt
    if ($LASTEXITCODE -ne 0) { throw 'Playlist regression checks failed' }
} finally {
    # Delete only the exact scratch directory created above, under the temp root.
    $resolved = [IO.Path]::GetFullPath($scratch)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if (!$resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected scratch path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
