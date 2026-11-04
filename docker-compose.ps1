#Requires -Version 5.1
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Targets)

Set-StrictMode -Version Latest

$dataDir = "$PSScriptRoot\mc_data"
$games   = @("minecraft", "hytale", "ark-ase", "ark-asa")

function Assert-Admin([string]$ArgLine) {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Start-Process powershell.exe "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" $ArgLine" -Verb RunAs
        exit
    }
}
function Write-Step([string]$msg) { Write-Host $msg -ForegroundColor Cyan }
function Write-OK([string]$msg)   { Write-Host "  $msg" -ForegroundColor Green }
function Test-ProtectedConfigName([string]$Name) {
    $Name -in @("PATH", "IFS", "BASH_ENV", "ENV", "DOCKER_HOST") -or $Name -like "LD_*"
}

<#
.NOTES
    The same rule as docker-compose.sh: only upper-case names are taken, and a name that changes how
    this script or its tools run is skipped with a warning.
#>
function Import-Config([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    foreach ($line in Get-Content $Path) {
        if ($line -match '^\s*#' -or $line -notmatch '=') { continue }
        $name, $value = $line -split '=', 2
        $name = $name.Trim()
        if ($name -cnotmatch '^[A-Z_][A-Z0-9_]*$') { continue }
        if (Test-ProtectedConfigName $name) {
            Write-Host "Warning: config.env sets $name, which is ignored." -ForegroundColor Yellow
            continue
        }
        Set-Item "env:$name" $value.Trim()
    }
}
# Hyper-V reserves random port ranges at boot and can take Minecraft's; the reservation is
# `store=active` so a stack deleted without `down` leaves nothing after the next reboot.
$minecraftPort = 25565
function Add-MinecraftPortReservation {
    net stop winnat  | Out-Null
    netsh int ipv4 add excludedportrange protocol=tcp startport=$minecraftPort numberofports=1 store=active | Out-Null
    net start winnat | Out-Null
}
function Remove-MinecraftPortReservation {
    netsh int ipv4 delete excludedportrange protocol=tcp startport=$minecraftPort numberofports=1 store=active | Out-Null
}
$usageColumnWidth = 17
function Show-Usage {
    $commandNames = $usage.Keys | Where-Object { $_ -ne "(no args)" } | ForEach-Object { ($_ -split ' ')[0] } | Select-Object -Unique
    Write-Host "Usage: .\docker-compose.ps1 [$($commandNames -join '|')]"
    foreach ($command in $usage.Keys) {
        if ($command.Length -lt $usageColumnWidth) {
            Write-Host ("  {0}{1}" -f $command.PadRight($usageColumnWidth), $usage[$command])
        } else {
            Write-Host "  $command"
            Write-Host ("  {0}{1}" -f "".PadRight($usageColumnWidth), $usage[$command])
        }
    }
    Write-Host "Data slots: $($dataSlots.Keys -join ', ')"
}

$dataSlots = [ordered]@{ mc = "mc_data"; hytale = "hytale_data"; "ark-ase" = "ark_ase_data"; "ark-asa" = "ark_asa_data" }
$consoles  = [ordered]@{
    minecraft = "game-minecraft"; hytale = "game-hytale"; playit = "game-playit"
    "ark-ase" = "game-ark-ase"; "ark-asa" = "game-ark-asa"
}
$usage = [ordered]@{
    "(no args)"                          = "create all containers (stopped) for Docker Desktop"
    "<game>..."                          = "run server(s) now: $($games -join ', ')"
    "down"                               = "stop and remove everything"
    "logs"                               = "follow logs"
    "vps"                                = "set up / verify the frp server on the VPS (TUNNEL=frp)"
    "console [name]"                     = "attach to a console: $($consoles.Keys -join ', ')"
    "data list"                          = "show data slots and their default (public template) source"
    "data status"                        = "show each slot's checked-out commit"
    "data use <slot> [owner/repo[@ref]]" = "point a slot at a data repo (no source = public template)"
    "help"                               = "show this help"
}

# Split-DataSource: the URL and ref of owner/repo[@ref] or a git URL[@ref]. The ref follows the last
# @ after a URL's user@, so git@host:owner/repo@ref keeps its user.
function Split-DataSource([string]$Source) {
    $user = ""
    $rest = $Source
    if ($Source -cmatch '^([A-Za-z][A-Za-z0-9+.-]*://[^/@]+@)(.*)$' -or $Source -cmatch '^([^/@:]+@)([^/:]+:.*)$') {
        $user = $Matches[1]
        $rest = $Matches[2]
    }
    $ref = "main"
    $at = $rest.LastIndexOf("@")
    if ($at -ge 0) {
        $ref = $rest.Substring($at + 1)
        $rest = $rest.Substring(0, $at)
    }
    if ($ref -eq "" -or $ref.StartsWith("-")) {
        Write-Host "A data ref must not be empty or start with '-': '$ref'" -ForegroundColor Red
        exit 1
    }
    $url = "$user$rest"
    if ($url -notmatch "://" -and -not $user) { $url = "https://github.com/$url.git" }
    return @{ Url = $url; Ref = $ref }
}

function Resolve-DataSource([string]$Path, [string]$Source) {
    if ([string]::IsNullOrEmpty($Source)) {
        return @{ Url = (git config -f .gitmodules "submodule.$Path.url"); Ref = "main" }
    }
    return Split-DataSource $Source
}

function Set-DataSource([string]$Path, [string]$Source) {
    $resolved = Resolve-DataSource $Path $Source
    Write-Step "Pointing $Path at $($resolved.Url) @ $($resolved.Ref)"
    if (-not (Test-Path "$Path\.git")) { git submodule update --init -- $Path 2>$null | Out-Null }
    git config "submodule.$Path.url" $resolved.Url
    git -C $Path remote set-url origin $resolved.Url
    git -C $Path fetch -q origin $resolved.Ref
    git -C $Path checkout -q FETCH_HEAD
    Write-OK "$Path now at $(git -C $Path rev-parse --short HEAD)"
}

function Invoke-Data([string[]]$Arguments) {
    $subcommand = if ($Arguments) { $Arguments[0].ToLower() } else { "list" }
    switch ($subcommand) {
        "list" {
            foreach ($slot in $dataSlots.Keys) {
                "{0,-9} {1,-14} {2}" -f $slot, $dataSlots[$slot], (git config -f .gitmodules "submodule.$($dataSlots[$slot]).url")
            }
        }
        "status" { git submodule status }
        "use" {
            $slot = if ($Arguments.Count -ge 2) { $Arguments[1].ToLower() } else { "" }
            if (-not $dataSlots.Contains($slot)) { Write-Host "Unknown data slot '$slot'" -ForegroundColor Red; Show-Usage; exit 1 }
            Set-DataSource $dataSlots[$slot] $(if ($Arguments.Count -ge 3) { $Arguments[2] } else { "" })
        }
        default { Show-Usage; exit 1 }
    }
}

function Enter-Console([string]$Name) {
    if (-not $Name) {
        $names = @($consoles.Keys)
        for ($index = 0; $index -lt $names.Count; $index++) { Write-Host "$($index + 1)) $($names[$index])" }
        $choice = Read-Host "Enter choice [1-$($names.Count)]"
        if ($choice -notmatch '^\d+$' -or [int]$choice -lt 1 -or [int]$choice -gt $names.Count) {
            Write-Host "Invalid choice." -ForegroundColor Red; exit 1
        }
        $Name = $names[[int]$choice - 1]
    }
    if (-not $consoles.Contains($Name.ToLower())) { Write-Host "Unknown console '$Name'" -ForegroundColor Red; Show-Usage; exit 1 }
    Write-Step "Attaching to $Name... (Ctrl+P, Ctrl+Q to detach)"
    docker attach $consoles[$Name.ToLower()]
}

function Stop-WithError([string]$Message) { Write-Host $Message -ForegroundColor Red; exit 1 }

# The config values that reach the remote commands and frps.toml must be plain. IPv6 is refused, as
# scp would read its colons as the path.
function Assert-FrpSettings {
    $port = 0
    if ($frpPort -notmatch '^[0-9]{1,5}\z' -or -not [int]::TryParse($frpPort, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        Stop-WithError "FRP_SERVER_PORT in config.env must be a port from 1 to 65535, not '$frpPort'"
    }
    if ($sshUser -cnotmatch '^[A-Za-z0-9._][A-Za-z0-9._-]*\z') {
        Stop-WithError "FRP_SSH_USER in config.env must be letters, digits, '.', '_' or '-', not starting with '-', not '$sshUser'"
    }
    if ($frpServer -cnotmatch '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\z') {
        Stop-WithError "FRP_SERVER_ADDR in config.env must be a host name or IPv4 address, not '$frpServer'"
    }
    if ($frpToken -match '["\\\r\n]') {
        Stop-WithError "FRP_TOKEN in config.env must not contain a double quote, a backslash or a line break"
    }
}

function Stop-OnVps([string]$Failure, [int]$ExitCode) {
    Stop-WithError "$Failure (exit $ExitCode). Retry with '.\docker-compose.ps1 vps', or debug: ssh -i $sshKey $sshUser@$frpServer"
}

function Invoke-RemoteStep([string]$Failure, [string]$Command) {
    & $sshExe @sshArgs $Command 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Stop-OnVps $Failure $LASTEXITCODE }
}

function Test-FrpsListening {
    return [bool]((& $sshExe @sshArgs "sudo ss -tln 2>/dev/null | grep -q ':$frpPort ' && echo UP" 2>$null) -match "UP")
}

# Provisions frps on the VPS over SSH if it isn't already running: installs
# Docker, opens the firewall, writes the token config, and starts the container.
# Idempotent - safe to call on every frp start. A frps that does not come up
# fails only with -Required, as `vps` asks.
function Ensure-Frps([switch]$Required) {
    if (-not $frpServer) { Stop-WithError "FRP_SERVER_ADDR not set in config.env" }
    Assert-FrpSettings
    if (-not (Test-Path $sshKey)) { Stop-WithError "SSH key not found: $sshKey" }
    # Git's ssh tolerates the key's file permissions; Windows' ssh.exe rejects
    # them on this drive. Prefer Git's, fall back to whatever ssh is on PATH.
    $sshExe = "ssh"; $scpExe = "scp"
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($git) {
        $bin = Join-Path (Split-Path (Split-Path $git.Source)) "usr\bin"
        if (Test-Path "$bin\ssh.exe") { $sshExe = "$bin\ssh.exe" }
        if (Test-Path "$bin\scp.exe") { $scpExe = "$bin\scp.exe" }
    }
    $sshArgs = @("-i", $sshKey, "-o", "StrictHostKeyChecking=accept-new", "-o", "ConnectTimeout=20", "--", "$sshUser@$frpServer")
    $scpArgs = @("-i", $sshKey, "-o", "StrictHostKeyChecking=accept-new", "-o", "ConnectTimeout=20", "--")

    Write-Step "Checking frps on $frpServer ..."
    if (Test-FrpsListening) { Write-OK "frps already listening on :$frpPort."; return }

    Write-Step "  Installing Docker if missing..."
    Invoke-RemoteStep "Could not install Docker on $frpServer" "command -v docker >/dev/null 2>&1 || (curl -fsSL https://get.docker.com | sudo sh)"

    Write-Step "  Opening firewall ports..."
    # No quotes in the remote command: PowerShell mangles embedded double-quotes
    # when passing to ssh.exe, which silently breaks the loop.
    Invoke-RemoteStep "Could not open the firewall ports on $frpServer" 'set -e; for p in 7000 25565; do sudo iptables -C INPUT -p tcp --dport $p -j ACCEPT 2>/dev/null || sudo iptables -I INPUT 1 -p tcp --dport $p -j ACCEPT; done; for p in 5520 7777 7778 7779 7780 19132 27015; do sudo iptables -C INPUT -p udp --dport $p -j ACCEPT 2>/dev/null || sudo iptables -I INPUT 1 -p udp --dport $p -j ACCEPT; done; sudo DEBIAN_FRONTEND=noninteractive apt-get install -y netfilter-persistent >/dev/null 2>&1 || true; sudo netfilter-persistent save >/dev/null 2>&1 || true'

    Write-Step "  Writing frps config and starting frps..."
    $tmpToml = Join-Path $env:TEMP "games-frps.toml"
    try {
        [System.IO.File]::WriteAllText($tmpToml, "bindPort = $frpPort`nauth.method = `"token`"`nauth.token = `"$frpToken`"`n", (New-Object System.Text.UTF8Encoding($false)))
        Invoke-RemoteStep "Could not create ~/frp on $frpServer; frps was not started" "mkdir -p ~/frp"
        & $scpExe @scpArgs $tmpToml "${sshUser}@${frpServer}:frp/frps.toml" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Stop-OnVps "Could not copy frps.toml to $frpServer; frps was not started" $LASTEXITCODE }
    } finally {
        Remove-Item $tmpToml -Force -ErrorAction SilentlyContinue
    }
    Invoke-RemoteStep "Could not start frps on $frpServer" 'sudo docker rm -f frps >/dev/null 2>&1; sudo docker run -d --name frps --restart unless-stopped --network host -v $HOME/frp/frps.toml:/etc/frp/frps.toml snowdreamtech/frps:0.69.1'

    Start-Sleep -Seconds 4
    if (Test-FrpsListening) {
        Write-OK "frps is up and listening on ${frpServer}:$frpPort."
    } else {
        Write-Host "frps not listening. Debug: ssh -i $sshKey $sshUser@$frpServer 'sudo docker logs frps'" -ForegroundColor Red
        if ($Required) { exit 1 }
    }
}

Set-Location $PSScriptRoot
if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Force $dataDir | Out-Null }

Import-Config "$PSScriptRoot\config.env"
if (-not $env:TUNNEL) { $env:TUNNEL = "playit" }
$tunnel = $env:TUNNEL.ToLower()
$env:TUNNEL = $tunnel

$frpServer = $env:FRP_SERVER_ADDR
$frpPort   = if ($env:FRP_SERVER_PORT) { $env:FRP_SERVER_PORT } else { "7000" }
$frpToken  = $env:FRP_TOKEN
$sshUser   = if ($env:FRP_SSH_USER) { $env:FRP_SSH_USER } else { "ubuntu" }
$sshKey    = if ($env:FRP_SSH_KEY)  { $env:FRP_SSH_KEY }  else { "vps/ssh-key" }
if ($sshKey -and -not [System.IO.Path]::IsPathRooted($sshKey)) { $sshKey = Join-Path $PSScriptRoot $sshKey }

$composeFiles = @("-f", "$PSScriptRoot\docker-compose.yml")

$action = if ($Targets) { $Targets[0].ToLower() } else { "" }
$rest   = @(if ($Targets -and $Targets.Count -gt 1) { $Targets[1..($Targets.Count - 1)] })

switch ($action) {
    "help"    { Show-Usage; break }
    "data"    { Invoke-Data $rest; break }
    "console" { Enter-Console $(if ($rest) { $rest[0] } else { "" }); break }
    "vps"  { Ensure-Frps -Required; break }
    "down" {
        Assert-Admin -ArgLine "down"
        Write-Step "Stopping everything..."
        docker compose $composeFiles --profile "*" down
        Remove-MinecraftPortReservation
        break
    }
    "logs" { docker compose $composeFiles --profile "*" logs -f; break }
    default {
        $selected = @()
        if ($action -ne "") {
            $selected = $Targets | ForEach-Object { $_.ToLower() }
            $unknown  = $selected | Where-Object { $_ -notin $games }
            if ($unknown) { Write-Host "Unknown server(s): $($unknown -join ', ')" -ForegroundColor Red; Show-Usage; exit 1 }
        }

        Assert-Admin -ArgLine ($selected -join ' ')

        if ($tunnel -eq "frp") { Ensure-Frps }

        Write-Step "Reserving ports from Hyper-V..."
        Add-MinecraftPortReservation

        Write-Step "Creating game containers (stopped); starting $tunnel + sync..."
        docker compose $composeFiles --profile "*" create
        docker compose $composeFiles --profile $tunnel up -d

        if ($selected) {
            $profileArgs = @("--profile", $tunnel)
            foreach ($g in $selected) { $profileArgs += @("--profile", $g) }
            Write-Step "Starting: $($selected -join ', ')"
            docker compose $composeFiles $profileArgs up -d
        }

        Write-OK "$tunnel + sync running; games are in Docker Desktop ready to start."
        Write-Host "`nPress Enter to exit..."
        $null = Read-Host
    }
}
