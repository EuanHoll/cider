# Start Safari in WSL (scripts/desktop.sh) and show its display in a browser window without toolbars.
$distro = 'safari-on-windows'
$drive, $rest = (Split-Path $PSScriptRoot) -split ':', 2
$script = "/mnt/$($drive.ToLower())$($rest -replace '\\', '/')/scripts/desktop.sh"
wsl.exe -d $distro -u root -- rm -f /root/safari-desktop/state
Start-Process wsl.exe -WindowStyle Hidden -ArgumentList (@('-d', $distro, '-u', 'root', '--', 'bash', $script) + $args)
Write-Host 'Starting Safari (the first time takes a minute)...'
for ($i = 0; $i -lt 180; $i++) {
    Start-Sleep 1
    if ((wsl.exe -d $distro -u root -- cat /root/safari-desktop/state 2>$null) -eq 'started') { break }
}
$address = wsl.exe -d $distro -u root -- cat /root/safari-desktop/address
if ($i -eq 180) { Write-Host 'Safari did not start. See /root/safari-desktop in the WSL distro.'; exit 1 }
$browser = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Google\Chrome\Application\chrome.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($browser) { Start-Process $browser "--app=$address", '--window-size=1620,1050' } else { Start-Process $address }
