@echo off
rem Add a Windows Firewall inbound rule for TCP 8765 (the bridge port) so
rem the iPad/phone can reach Nex Bridge over LAN/Tailscale.
rem Needs an elevated prompt: right-click -> Run as administrator.
netsh advfirewall firewall show name "Nex Bridge 8765" >nul 2>&1
if %errorlevel%==0 (
    echo Rule "Nex Bridge 8765" already exists - nothing to do.
) else (
    netsh advfirewall firewall add rule name="Nex Bridge 8765" dir=in action=allow protocol=TCP localport=8765
    if errorlevel 1 (
        echo FAILED to add the rule - is this prompt elevated as admin?
    ) else (
        echo Added inbound rule "Nex Bridge 8765" for TCP 8765.
    )
)
pause