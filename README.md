# game-compose

A Docker stack for self-hosting several game servers (Minecraft, Hytale, ARK: Survival Evolved, ARK: Survival Ascended) behind a single public tunnel, with each server's data kept in its own **swappable data repo**.

## Servers

| slot | service | image |
| --- | --- | --- |
| `mc` | Minecraft (Java) | `itzg/minecraft-server` |
| `hytale` | Hytale (experimental) | `deinfreu/hytale-server` |
| `ark-ase` | ARK: Survival Evolved | `hermsi/ark-server` |
| `ark-asa` | ARK: Survival Ascended | `acekorneya/asa_server` |

All servers share one tunnel container so only the tunnel is exposed. Choose the
provider with `TUNNEL=playit` (default) or `TUNNEL=frp` in `config.env`.

## Quick start

Requires [Docker](https://docs.docker.com/get-docker/).

```sh
git clone --recursive https://github.com/intisy-compose/game-compose
cd game-compose
cp config.env.example config.env      # set TUNNEL + provider credentials

.\docker-compose.ps1                  # Windows (PowerShell 5.1); `help` lists every command
./docker-compose.sh                   # Linux (bash 4.3+, docker, git, ssh); the same commands
```

`--recursive` checks out the **public template** data for every slot, so the stack
runs immediately. With no arguments the CLI creates every container stopped and
starts only the tunnel; name games (`minecraft`, `hytale`, `ark-ase`, `ark-asa`) to
start them as well. Attach to a server console with `console [name]`; `down` removes
every container.

On Windows the ps1 re-launches itself elevated and reserves Minecraft's port 25565
from Hyper-V until `down`; Linux needs neither, so the sh does neither. Windows users
keep the ps1: the sh also runs from Git Bash, but without that reservation Hyper-V
can take the port at the next boot.

## Data repos (swappable)

Each server's configuration lives in its own git repo mounted into the slot
directory (`mc_data`, `hytale_data`, `ark_ase_data`, `ark_asa_data`). The committed
default is a **public template** (`intisy-compose/<game>-server-data-template`) so a
fresh clone works and exposes nothing private. Keep your real servers in private
repos and switch on the go:

```powershell
.\docker-compose.ps1 data list                                        # slots and their default source
.\docker-compose.ps1 data use mc intisy-compose/mc-server-data        # your private data
.\docker-compose.ps1 data use mc intisy-compose/mc-server-data@winter # a specific branch
.\docker-compose.ps1 data use mc                                      # restore the public template
```

On Linux the same lines run as `./docker-compose.sh data ...`. Maintain as many data
repos or branches as you like and point a slot at whichever you want to run. Worlds,
saves and logs are gitignored in the data repos - commit configuration, not runtime
state. A ref follows the last `@`, so `git@host:owner/repo.git@winter` works too.

## Public exposure

`TUNNEL=frp` provisions an `frps` server on your VPS over SSH. Generate your own
SSH key into `vps/ssh-key` (gitignored) and set a matching `auth.token` in
`vps/frps.toml` and `FRP_TOKEN` in `config.env`. On Linux the key must be readable
by you alone (`chmod 600 vps/ssh-key`), as OpenSSH refuses any other; the sh checks
that before it connects. `vps` fails on any step that fails, and when frps does not
come up; starting the games with `TUNNEL=frp` goes on in that last case. The config
values that reach the VPS are checked first: a port from 1 to 65535, a plain user
name, a host name or IPv4 address, and a token without `"`, `\` or a line break.
The token reaches the VPS in a private temporary file copied with `scp`, never on a
command line. `TUNNEL=playit` uses a [playit.gg](https://playit.gg/) agent instead
(`PLAYIT_SECRET`).

## Tests

`tests/cli/run.sh` tests the Linux CLI against fakes of docker, ssh, scp, git and
sleep, so no container starts and no VPS is contacted; CI runs it on every push.

## License

[![MIT License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
