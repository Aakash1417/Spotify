# Builds Vibify for Windows:  powershell -ExecutionPolicy Bypass -File build_windows.ps1
#   -LinksOnly   only link the plugins, before `flutter run` or `flutter test integration_test`
#   -Shortcut    also put a Vibify shortcut on the desktop
#   -Flutter     the flutter command to use
param([switch]$LinksOnly, [switch]$Shortcut, [string]$Flutter)

Set-Location $PSScriptRoot
if (-not $Flutter) {
    $separate = 'C:\Development\flutter-stable\bin\flutter.bat'
    $Flutter = if (Test-Path $separate) { $separate } else { 'flutter' }
}

# May fail on the symlinks below, after it has written the list of plugins.
& $Flutter pub get

# Flutter links plugins with symlinks, which Windows may refuse to create even
# with Developer Mode on. Junctions need no permission and work the same.
$links = 'windows\flutter\ephemeral\.plugin_symlinks'
New-Item -ItemType Directory -Force $links | Out-Null
$plugins = (Get-Content .flutter-plugins-dependencies -Raw | ConvertFrom-Json).plugins.windows
foreach ($plugin in $plugins) {
    $link = Join-Path (Resolve-Path $links) $plugin.name
    if (-not (Test-Path $link)) {
        New-Item -ItemType Junction -Path $link -Target $plugin.path.TrimEnd('\', '/') | Out-Null
    }
}
if ($LinksOnly) { return }

& $Flutter build windows --release
if ($LASTEXITCODE -eq 0) {
    $exe = "$PSScriptRoot\build\windows\x64\runner\Release\vibify.exe"
    Write-Host "Built $exe"
    if ($Shortcut) {
        $desktop = [Environment]::GetFolderPath('Desktop')
        $link = (New-Object -ComObject WScript.Shell).CreateShortcut("$desktop\Vibify.lnk")
        $link.TargetPath = $exe
        $link.WorkingDirectory = Split-Path $exe
        # Windows caches the icon it took from the .exe, even after a rebuild
        # changes it, so point at the icon file instead.
        $link.IconLocation = "$PSScriptRoot\windows\runner\resources\app_icon.ico,0"
        $link.Save()
        ie4uinit.exe -show
    }
}
exit $LASTEXITCODE
