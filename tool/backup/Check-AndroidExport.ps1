# Compile production code against the real SDK and Flutter embedding first.
# The JVM fixtures replace only the Android host and native reply boundary.
param(
    [Parameter(Mandatory = $true)][string]$Java,
    [Parameter(Mandatory = $true)][string]$CompilerClasspath,
    [Parameter(Mandatory = $true)][string]$KotlinStdlib,
    [Parameter(Mandatory = $true)][string]$AndroidJar,
    [Parameter(Mandatory = $true)][string]$FlutterEmbeddingJar
)

$ErrorActionPreference = 'Stop'
$javaFile = Get-Item -LiteralPath $Java
$javac = Join-Path $javaFile.DirectoryName ("javac" + $javaFile.Extension)
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$output = Join-Path $repo 'build/b0-android-export-fixture'
$nativeClasses = Join-Path $output 'native'
$queueClasses = Join-Path $output 'queue'
New-Item -ItemType Directory -Path $nativeClasses, $queueClasses -Force | Out-Null
$sep = [IO.Path]::PathSeparator
$platform = "$KotlinStdlib$sep$FlutterEmbeddingJar$sep$AndroidJar"

$native = Join-Path $repo 'android/app/src/main/kotlin/com/example/shiroha_quiz/backup'
$kotlin = @(Get-ChildItem -LiteralPath $native -Filter '*.kt' | Sort-Object Name | ForEach-Object FullName)
$kotlin += Join-Path $PSScriptRoot 'AndroidExportFixture.kt'
& $Java -cp $CompilerClasspath 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler' -no-stdlib -no-reflect -jvm-target '17' -classpath $platform -d $nativeClasses @kotlin
if ($LASTEXITCODE -ne 0) { throw 'Android backup compilation failed' }

& $Java -cp "$nativeClasses$sep$KotlinStdlib" 'com.example.shiroha_quiz.backup.AndroidExportFixtureKt'
if ($LASTEXITCODE -ne 0) { throw 'Android backup JVM fixture failed' }

$fixture = Join-Path $PSScriptRoot 'queued_channel'
$sources = @(Get-ChildItem -LiteralPath $fixture -Recurse -Filter '*.java' | Sort-Object FullName | ForEach-Object FullName)
& $javac --release '17' -encoding UTF-8 -cp "$nativeClasses$sep$platform" -d $queueClasses @sources
if ($LASTEXITCODE -ne 0) { throw 'Flutter queue fixture compilation failed' }

& $Java -cp "$queueClasses$sep$nativeClasses$sep$platform" 'io.flutter.embedding.engine.dart.QueuedReserveFixture' $output
if ($LASTEXITCODE -ne 0) { throw 'Flutter queue fixture failed' }
