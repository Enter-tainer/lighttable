$ErrorActionPreference = "Stop"

$src = Join-Path $PSScriptRoot "install"
$dst = "C:\Program Files\lighttable"
$oldUninst = "C:\Program Files\darktable\unins000.exe"
$logFile = Join-Path $PSScriptRoot "install_to_system.log"

Start-Transcript -Path $logFile -Force | Out-Null

try {
    # 1. Stop any running darktable instance
    Get-Process -Name "darktable" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500

    # 2. Uninstall official Darktable silently (keeps %LOCALAPPDATA%\darktable user data intact)
    if (Test-Path $oldUninst) {
        Write-Output "Uninstalling official Darktable via $oldUninst ..."
        $u = Start-Process -FilePath $oldUninst -ArgumentList "/VERYSILENT", "/NORESTART" -Wait -PassThru
        Write-Output "Official uninstaller exit code: $($u.ExitCode)"
        Start-Sleep -Seconds 1
    }
    if (Test-Path "C:\Program Files\darktable") {
        Remove-Item -Recurse -Force "C:\Program Files\darktable" -ErrorAction SilentlyContinue
    }

    # 3. Copy our built lighttable installation to C:\Program Files\lighttable
    Write-Output "Installing lighttable to $dst ..."
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    & robocopy $src $dst /MIR /R:2 /W:1 /NFL /NDL /NJH /NJS | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy failed with exit code $LASTEXITCODE"
    }

    # 4. Create Start Menu shortcut
    $smDir = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\lighttable"
    New-Item -ItemType Directory -Force -Path $smDir | Out-Null
    $wsh = New-Object -ComObject WScript.Shell
    $lnk = $wsh.CreateShortcut("$smDir\lighttable.lnk")
    $lnk.TargetPath = "$dst\bin\darktable.exe"
    $lnk.WorkingDirectory = "$dst\bin"
    $lnk.IconLocation = "$dst\bin\darktable.exe,0"
    $lnk.Description = "lighttable (Darktable 5.8 fork with top-to-bottom UI and Windows HDR)"
    $lnk.Save()

    # 5. Create uninstaller script and Windows Apps & Features registration
    $uninstScript = "$dst\uninstall.ps1"
    @"
Get-Process -Name "darktable" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force "$smDir" -ErrorAction SilentlyContinue
Remove-Item -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\lighttable" -Force -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force "$dst" -ErrorAction SilentlyContinue
"@ | Set-Content -Path $uninstScript -Encoding UTF8

    $regPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\lighttable"
    New-Item -Path $regPath -Force | Out-Null
    Set-ItemProperty -Path $regPath -Name "DisplayName" -Value "lighttable (darktable 5.8 HDR fork)"
    Set-ItemProperty -Path $regPath -Name "DisplayVersion" -Value "5.8.0-lighttable"
    Set-ItemProperty -Path $regPath -Name "Publisher" -Value "lighttable (local build)"
    Set-ItemProperty -Path $regPath -Name "InstallLocation" -Value $dst
    Set-ItemProperty -Path $regPath -Name "DisplayIcon" -Value "$dst\bin\darktable.exe"
    Set-ItemProperty -Path $regPath -Name "UninstallString" -Value "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$uninstScript`""
    Set-ItemProperty -Path $regPath -Name "NoModify" -Value 1 -Type DWord
    Set-ItemProperty -Path $regPath -Name "NoRepair" -Value 1 -Type DWord

    Write-Output "SUCCESS: lighttable installed to $dst"
}
finally {
    Stop-Transcript | Out-Null
}
