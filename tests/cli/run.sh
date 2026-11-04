#!/usr/bin/env bash
# shellcheck disable=SC2016 # patterns hold a literal $
# The Linux CLI's tests: each case copies the CLI into a scratch stack and runs it against a fake
# docker, ssh, scp, git and sleep first on PATH, so no container starts and no VPS is contacted.
# Plain bash: an `ok` or `FAIL` line per case, non-zero exit on any failure.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repository=$(cd "$here/../.." && pwd)
fakes="$here/fakes"
scratch=$(mktemp -d)
stack="$scratch/game-compose"
state="$scratch/state"
REAL_GIT=$(command -v git)
export REAL_GIT
trap 'rm -rf "$scratch"' EXIT

failures=0
case_name=""
case_failed=false
output=""
status=0
input=""

new_stack() {
    rm -rf "$stack" "$state"
    mkdir -p "$stack/vps" "$state" "$scratch/tmp"
    cp "$repository/docker-compose.sh" "$repository/docker-compose.yml" "$repository/.gitmodules" "$stack/"
    : >"$state/calls"
    write_config TUNNEL=playit PLAYIT_SECRET=playit-secret-value
}

# write_config LINES...: config.env holds exactly LINES.
write_config() { printf '%s\n' "$@" >"$stack/config.env"; }

# write_frp_config: a filled frp setup with a private key in vps/ssh-key.
write_frp_config() {
    write_config TUNNEL=frp FRP_SERVER_ADDR=vps.example.org FRP_SERVER_PORT=7000 FRP_TOKEN=frp-token-value \
        FRP_SSH_USER=ubuntu FRP_SSH_KEY=vps/ssh-key
    printf 'not a real key\n' >"$stack/vps/ssh-key"
    chmod 600 "$stack/vps/ssh-key"
}

begin() {
    case_name=$1
    case_failed=false
    output=""
    input=""
    new_stack
}

finish() {
    if $case_failed; then
        failures=$((failures + 1))
        printf '     %s\n' "${output//$'\n'/$'\n'     }"
    else
        echo "ok   $case_name"
    fi
}

# skip REASON: the case cannot run on this host, which is said, not counted as a pass or a failure.
skip() { echo "skip $case_name: $1"; }

# run_cli ARGUMENTS...: runs the scratch CLI with the fakes from the scratch folder, with $input on
# stdin, keeping its output and exit code.
run_cli() {
    output=$(cd "$scratch" && printf '%s' "$input" | PATH="$fakes:$PATH" FAKE_DOCKER_DIR="$state" \
        COMPOSE_PROJECT_NAME=someone-elses-project TMPDIR="$scratch/tmp" bash "$stack/docker-compose.sh" "$@" 2>&1)
    status=$?
}

check() {
    local description=$1
    shift
    if ! "$@"; then
        $case_failed || echo "FAIL $case_name"
        echo "     - $description"
        case_failed=true
    fi
}

status_is() { [ "$status" -eq "$1" ]; }
said() { grep -qF -- "$1" <<<"$output"; }
not_said() { ! said "$1"; }
called() { grep -qE -- "$1" "$state/calls"; }
not_called() { ! called "$1"; }
calls_are() { [ "$(cat "$state/calls")" = "$(printf '%s\n' "$@")" ]; }
no_calls() { [ ! -s "$state/calls" ]; }
container_is() { grep -qxF -- "$1 $2" "$state/containers"; }
no_container() { [ ! -s "$state/containers" ]; }
container_count_is() { [ "$(grep -c . "$state/containers")" -eq "$1" ]; }
on_linux() { [ -z "${MSYSTEM:-}" ]; }
contains_text() { [[ $output == *"$1"* ]]; }

# called_first PATTERN: the first call matches PATTERN.
called_first() { head -n 1 "$state/calls" | grep -qE -- "$1"; }

# stack_path: the scratch stack's folder as the CLI names it, a Windows path under Git Bash.
stack_path() { if on_linux; then echo "$stack"; else (cd "$stack" && pwd -W); fi; }

# shows_usage: the output is the usage text, with the default and every command of the ps1.
shows_usage() {
    said "Usage: ./docker-compose.sh [<game>...|down|logs|vps|console|data|help]" &&
        said "  (no args)        create all containers (stopped) for Docker Desktop" &&
        said "  data use <slot> [owner/repo[@ref]]" && said "Data slots: mc, hytale, ark-ase, ark-asa"
}

all_games_created_and_stopped() {
    local game
    for game in game-minecraft game-hytale game-ark-ase game-ark-asa; do container_is "$game" created || return 1; done
}

# ps1_usage_keys: the keys of the ps1's usage table, one per line.
ps1_usage_keys() {
    tr -d '\r' <"$repository/docker-compose.ps1" |
        awk '/^\$usage = \[ordered\]@\{/ { inside = 1; next } inside && /^\}/ { exit }
             inside { key = $0; sub(/^[[:space:]]*"/, "", key); sub(/".*/, "", key); print key }'
}

## usage

begin "help lists every key of the ps1's usage table and exits 0"
run_cli help
check "exits 0" status_is 0
check "is the usage" shows_usage
while read -r key; do
    check "lists '$key'" said "  $key"
done < <(ps1_usage_keys)
check "calls nothing" no_calls
finish

begin "help is case-insensitive and takes no argument"
run_cli HELP
check "exits 0" status_is 0
check "is the usage" shows_usage
run_cli help me
check "an argument fails" status_is 1
check "with the usage" shows_usage
finish

begin "an unknown command is an unknown server, with the usage and nothing called"
run_cli frobnicate
check "exits 1" status_is 1
check "names it" said "Unknown server(s): frobnicate"
check "shows the usage" shows_usage
check "calls nothing" no_calls
finish

begin "an option is no game either"
run_cli --fresh
check "exits 1" status_is 1
check "names it" said "Unknown server(s): --fresh"
check "calls nothing" no_calls
finish

## the default: create every container stopped

begin "no arguments create every container stopped and start only the tunnel"
run_cli
check "exits 0" status_is 0
check "creates every profile, then starts the tunnel's" calls_are \
    "compose -f docker-compose.yml --profile * create" \
    "compose -f docker-compose.yml --profile playit up -d"
check "every game is created and stopped" all_games_created_and_stopped
check "the tunnel runs" container_is game-playit running
check "the frp tunnel is created, not started" container_is game-frp created
check "nothing else exists" container_count_is 6
check "says what it does" said "Creating game containers (stopped); starting playit + sync..."
check "says it is done" said "playit + sync running; games are in Docker Desktop ready to start."
check "starts no game" not_said "Starting:"
check "reserves no port" not_said "Reserving ports"
check "waits for no Enter" not_said "Press Enter"
check "unsets COMPOSE_PROJECT_NAME" [ "$(cat "$state/compose-project-name")" = unset ]
check "creates mc_data" [ -d "$stack/mc_data" ]
finish

begin "a second run keeps the containers stopped and the tunnel running"
run_cli
run_cli
check "exits 0" status_is 0
check "every game is still created and stopped" all_games_created_and_stopped
check "the tunnel runs" container_is game-playit running
finish

begin "named games start with the tunnel, the rest stay stopped"
run_cli minecraft Ark-ASA
check "exits 0" status_is 0
check "creates every container first" called_first "compose -f docker-compose.yml --profile \* create"
check "starts the named games with the tunnel" called "^compose -f docker-compose.yml --profile playit --profile minecraft --profile ark-asa up -d$"
check "says which" said "Starting: minecraft, ark-asa"
check "minecraft runs" container_is game-minecraft running
check "ark-asa runs" container_is game-ark-asa running
check "hytale is stopped" container_is game-hytale created
check "ark-ase is stopped" container_is game-ark-ase created
finish

begin "an unknown game among known ones starts nothing"
run_cli minecraft tetris pong
check "exits 1" status_is 1
check "names the unknown ones" said "Unknown server(s): tetris, pong"
check "shows the usage" shows_usage
check "calls nothing" no_calls
finish

begin "the tunnel comes from config.env, lowercased, and reaches compose through the environment"
write_config TUNNEL=FRP FRP_SERVER_ADDR= PLAYIT_SECRET=playit-secret-value
run_cli
check "exits 1 for the missing VPS address" status_is 1
check "says so" said "FRP_SERVER_ADDR not set in config.env"
check "creates nothing" no_calls
write_config ' TUNNEL = Playit ' '# TUNNEL=frp' 'PLAYIT_SECRET=playit-secret-value'
run_cli
check "exits 0" status_is 0
check "starts playit" called "^compose -f docker-compose.yml --profile playit up -d$"
check "exports the lowercased tunnel" [ "$(cat "$state/tunnel")" = playit ]
check "the secret reaches compose in the environment" [ "$(cat "$state/playit-secret")" = playit-secret-value ]
check "and on no command line" not_called "playit-secret-value"
finish

begin "without config.env the tunnel is playit"
rm "$stack/config.env"
run_cli
check "exits 0" status_is 0
check "starts playit" called "^compose -f docker-compose.yml --profile playit up -d$"
finish

begin "a failed create stops before anything starts"
echo 1 >"$state/create-exit"
run_cli
check "fails" status_is 1
check "starts nothing" not_called " up -d$"
finish

begin "TUNNEL=frp provisions frps first, then starts frp"
write_frp_config
echo yes >"$state/frps-up"
run_cli hytale
check "exits 0" status_is 0
check "checks frps first" called_first "^ssh "
check "frps already runs" said "frps already listening on :7000."
check "starts frp and hytale" called "^compose -f docker-compose.yml --profile frp --profile hytale up -d$"
check "frp runs" container_is game-frp running
check "playit is created, not started" container_is game-playit created
finish

## down and logs

begin "down removes every container of every profile"
run_cli minecraft
run_cli down
check "exits 0" status_is 0
check "says so" said "Stopping everything..."
check "downs every profile" called "^compose -f docker-compose.yml --profile \* down$"
check "no container is left" no_container
check "touches no port reservation" not_said "netsh"
finish

begin "down takes no argument"
run_cli down now
check "exits 1" status_is 1
check "shows the usage" shows_usage
check "calls nothing" no_calls
finish

begin "a failed compose down fails down"
echo 1 >"$state/down-exit"
run_cli down
check "fails" status_is 1
check "reached compose down" called "^compose -f docker-compose.yml --profile \* down$"
finish

begin "logs follows every profile"
run_cli logs
check "exits 0" status_is 0
check "follows" calls_are "compose -f docker-compose.yml --profile * logs -f"
run_cli logs minecraft
check "takes no argument" status_is 1
finish

## vps

begin "vps refuses without FRP_SERVER_ADDR"
run_cli vps
check "exits 1" status_is 1
check "says so" said "FRP_SERVER_ADDR not set in config.env"
check "contacts nothing" no_calls
finish

begin "vps refuses without the key"
write_frp_config
rm "$stack/vps/ssh-key"
run_cli vps
check "exits 1" status_is 1
check "names the key" said "SSH key not found: $(stack_path)/vps/ssh-key"
check "contacts nothing" no_calls
finish

begin "vps refuses a key that others can read, before any ssh"
if on_linux; then
    write_frp_config
    chmod 644 "$stack/vps/ssh-key"
    run_cli vps
    check "exits 1" status_is 1
    check "says why and how to fix it" said "SSH key $(stack_path)/vps/ssh-key is readable by others (644), so ssh refuses it; run: chmod 600 $(stack_path)/vps/ssh-key"
    check "contacts nothing" no_calls
    chmod 640 "$stack/vps/ssh-key"
    run_cli vps
    check "refuses a group-readable key too" status_is 1
    chmod 400 "$stack/vps/ssh-key"
    echo yes >"$state/frps-up"
    run_cli vps
    check "accepts an owner-only key" status_is 0
    finish
else
    skip "NTFS reports every file as 0644, so Git Bash skips the key check"
fi

begin "the default with TUNNEL=frp refuses a key that others can read and creates nothing"
if on_linux; then
    write_frp_config
    chmod 644 "$stack/vps/ssh-key"
    run_cli
    check "exits 1" status_is 1
    check "says how to fix it" said "run: chmod 600 $(stack_path)/vps/ssh-key"
    check "calls nothing" no_calls
    finish
else
    skip "NTFS reports every file as 0644, so Git Bash skips the key check"
fi

begin "Git Bash skips the key check, as Git's ssh tolerates the mode"
if on_linux; then
    skip "runs only under Git Bash"
else
    write_frp_config
    chmod 644 "$stack/vps/ssh-key"
    echo yes >"$state/frps-up"
    run_cli vps
    check "exits 0" status_is 0
    check "checks frps" said "frps already listening on :7000."
    finish
fi

begin "vps leaves a running frps alone"
write_frp_config
echo yes >"$state/frps-up"
run_cli vps
check "exits 0" status_is 0
check "one check, over the key, as the configured user" calls_are \
    "ssh -i $(stack_path)/vps/ssh-key -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 ubuntu@vps.example.org sudo ss -tln 2>/dev/null | grep -q ':7000 ' && echo UP"
check "says so" said "frps already listening on :7000."
finish

begin "vps provisions a missing frps with the pinned image, the token only in a private file"
write_frp_config
echo after-run >"$state/frps-up"
run_cli vps
check "exits 0" status_is 0
check "installs docker" called "^ssh .* command -v docker >/dev/null 2>&1 \|\| \(curl -fsSL https://get.docker.com \| sudo sh\)$"
check "opens the firewall" called "^ssh .* for p in 7000 25565; do sudo iptables -C INPUT -p tcp --dport \\\$p -j ACCEPT"
check "makes the folder" called "^ssh .* mkdir -p ~/frp$"
check "copies the config" called "^scp -i [^ ]+/vps/ssh-key -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 [^ ]+ ubuntu@vps.example.org:frp/frps.toml$"
check "runs the pinned frps" called "^ssh .* sudo docker rm -f frps >/dev/null 2>&1; sudo docker run -d --name frps --restart unless-stopped --network host -v \\\$HOME/frp/frps.toml:/etc/frp/frps.toml snowdreamtech/frps:0.69.1$"
check "waits, then checks again" [ "$(tail -n 2 "$state/calls" | head -n 1)" = "sleep 4" ]
check "the last call is the check" [ "$(tail -n 1 "$state/calls" | grep -c 'ss -tln')" -eq 1 ]
check "says it is up" said "frps is up and listening on vps.example.org:7000."
check "sends the token config" [ "$(cat "$state/sent-frps.toml")" = "$(printf '%s\n' 'bindPort = 7000' 'auth.method = "token"' 'auth.token = "frp-token-value"')" ]
check "the token is on no command line" not_called "frp-token-value"
check "the temporary file is gone" [ -z "$(ls -A "$scratch/tmp" 2>/dev/null)" ]
if on_linux; then check "the temporary file was private" [ "$(cat "$state/sent-frps.mode")" = 600 ]; fi
finish

begin "vps says how to debug a frps that does not come up, as the ps1 does"
write_frp_config
write_config TUNNEL=frp FRP_SERVER_ADDR=vps.example.org FRP_SERVER_PORT=7100 FRP_TOKEN=frp-token-value \
    FRP_SSH_USER=admin FRP_SSH_KEY="$scratch/elsewhere-key"
cp "$stack/vps/ssh-key" "$scratch/elsewhere-key"
chmod 600 "$scratch/elsewhere-key"
run_cli vps
check "exits 0, as the ps1 does" status_is 0
check "takes the absolute key and the port as given" called "^ssh -i $scratch/elsewhere-key .* admin@vps.example.org sudo ss -tln 2>/dev/null \| grep -q ':7100 ' && echo UP$"
check "prints the debug line" said "frps not listening. Debug: ssh -i $scratch/elsewhere-key admin@vps.example.org 'sudo docker logs frps'"
finish

begin "vps takes no argument"
run_cli vps now
check "exits 1" status_is 1
check "contacts nothing" no_calls
finish

## console

begin "console attaches to the named server, case-insensitively"
run_cli console Minecraft
check "exits 0" status_is 0
check "says how to detach" said "Attaching to Minecraft... (Ctrl+P, Ctrl+Q to detach)"
check "attaches" calls_are "attach game-minecraft"
finish

begin "console without a name offers the menu"
input=$'3\n'
run_cli console
check "exits 0" status_is 0
check "lists the consoles" contains_text "$(printf '%s\n' '1) minecraft' '2) hytale' '3) playit' '4) ark-ase' '5) ark-asa')"
check "attaches to the choice" calls_are "attach game-playit"
finish

begin "console refuses a choice off the menu"
for choice in 0 6 x ""; do
    input="$choice"$'\n'
    run_cli console
    check "'$choice' exits 1" status_is 1
    check "'$choice' is invalid" said "Invalid choice."
done
input=""
run_cli console
check "no answer at all is invalid too" said "Invalid choice."
check "attaches to nothing" no_calls
finish

begin "console refuses an unknown name and a second argument"
run_cli console tetris
check "exits 1" status_is 1
check "names it" said "Unknown console 'tetris'"
check "shows the usage" shows_usage
run_cli console minecraft hytale
check "two names exit 1" status_is 1
check "attaches to nothing" no_calls
finish

## data

begin "data and data list show the four slots and their templates"
run_cli data
check "exits 0" status_is 0
check "mc" said "mc        mc_data        https://github.com/intisy-compose/mc-server-data-template.git"
check "hytale" said "hytale    hytale_data    https://github.com/intisy-compose/hytale-server-data-template.git"
check "ark-ase" said "ark-ase   ark_ase_data   https://github.com/intisy-compose/ark-ase-server-data-template.git"
check "ark-asa" said "ark-asa   ark_asa_data   https://github.com/intisy-compose/ark-asa-server-data-template.git"
default_output=$output
run_cli data LIST
check "list is the same" [ "$output" = "$default_output" ]
run_cli data list all
check "list takes no argument" status_is 1
finish

begin "data status shows every slot's commit"
run_cli data status
check "exits 0" status_is 0
check "asks git" called "^git submodule status$"
run_cli data status mc
check "takes no argument" status_is 1
finish

begin "data use points a slot at owner/repo@ref"
mkdir -p "$stack/mc_data/.git"
run_cli data use MC intisy-compose/mc-server-data@winter
check "exits 0" status_is 0
check "says where" said "Pointing mc_data at https://github.com/intisy-compose/mc-server-data.git @ winter"
check "points the slot" calls_are \
    "git config submodule.mc_data.url https://github.com/intisy-compose/mc-server-data.git" \
    "git -C mc_data remote set-url origin https://github.com/intisy-compose/mc-server-data.git" \
    "git -C mc_data fetch -q origin winter" \
    "git -C mc_data checkout -q FETCH_HEAD" \
    "git -C mc_data rev-parse --short HEAD"
check "says the commit" said "mc_data now at 0abc123"
check "commits nothing" not_called "^git (add|commit|push)"
finish

begin "data use without a source goes back to the public template on main"
run_cli data use ark-asa
check "exits 0" status_is 0
check "initialises the missing submodule" called "^git submodule update --init -- ark_asa_data$"
check "the template" said "Pointing ark_asa_data at https://github.com/intisy-compose/ark-asa-server-data-template.git @ main"
finish

begin "data use takes a git URL as it is"
mkdir -p "$stack/hytale_data/.git"
run_cli data use hytale https://git.example.org/me/hytale.git
check "exits 0" status_is 0
check "keeps the URL" said "Pointing hytale_data at https://git.example.org/me/hytale.git @ main"
finish

begin "data use refuses an unknown slot, a missing one and extra arguments"
run_cli data use minecraft
check "exits 1" status_is 1
check "names it" said "Unknown data slot 'minecraft'"
check "shows the usage" shows_usage
run_cli data use
check "no slot exits 1" status_is 1
check "names the empty slot, as the ps1 does" said "Unknown data slot ''"
run_cli data use mc owner/repo extra
check "a third argument exits 1" status_is 1
run_cli data use mc --force
check "an option exits 1" status_is 1
check "touches no slot" no_calls
run_cli data pull
check "an unknown subcommand exits 1" status_is 1
check "with the usage" shows_usage
finish

echo
if [ "$failures" -eq 0 ]; then echo "all cases pass"; else echo "$failures cases fail"; fi
[ "$failures" -eq 0 ]
