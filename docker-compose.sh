#!/usr/bin/env bash
# The Linux CLI, with the same commands and messages as docker-compose.ps1. What only Windows needs
# lies inside the default command and `down`, not in a command of its own: the UAC re-launch, the
# Hyper-V port reservation for Minecraft and the closing "Press Enter", none of which Linux has.
if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 3 ]; }; then
    echo "docker-compose.sh needs bash 4.3 or newer; this is bash $BASH_VERSION" >&2
    exit 1
fi
set -euo pipefail
# shellcheck disable=SC2034 # read by the CLI parity check, not here
windows_only=()

here=$(cd "$(dirname "$0")" && pwd)
# Git Bash on Windows: docker.exe needs a Windows path here, and must get container paths unrewritten.
if [ -n "${MSYSTEM:-}" ]; then here=$(cd "$here" && pwd -W); export MSYS_NO_PATHCONV=1; fi

config_file="$here/config.env"
compose=(docker compose -f "$here/docker-compose.yml")
games=(minecraft hytale ark-ase ark-asa)
data_slot_names=(mc hytale ark-ase ark-asa)
data_slot_paths=(mc_data hytale_data ark_ase_data ark_asa_data)
console_names=(minecraft hytale playit ark-ase ark-asa)
console_containers=(game-minecraft game-hytale game-playit game-ark-ase game-ark-asa)
frps_image=snowdreamtech/frps:0.69.1

step() { printf '\033[36m%s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m%s\033[0m\n' "$*"; }
err()  { printf '\033[31m%s\033[0m\n' "$*" >&2; }
fail() { err "$*"; exit 1; }

usage() {
    cat <<'EOF'
Usage: ./docker-compose.sh [<game>...|down|logs|vps|console|data|help]
  (no args)        create all containers (stopped) for Docker Desktop
  <game>...        run server(s) now: minecraft, hytale, ark-ase, ark-asa
  down             stop and remove everything
  logs             follow logs
  vps              set up / verify the frp server on the VPS (TUNNEL=frp)
  console [name]   attach to a console: minecraft, hytale, playit, ark-ase, ark-asa
  data list        show data slots and their default (public template) source
  data status      show each slot's checked-out commit
  data use <slot> [owner/repo[@ref]]
                   point a slot at a data repo (no source = public template)
  help             show this help
Data slots: mc, hytale, ark-ase, ark-asa
EOF
}

usage_error() { usage; exit 1; }

no_options() { [ $# -eq 0 ] || usage_error; }

lowercase() { printf '%s' "${1,,}"; }

# index_of WORD WORDS...: the position of WORD among WORDS, or a failure when it is not there.
index_of() {
    local word=$1 index=0 candidate
    shift
    for candidate in "$@"; do
        if [ "$candidate" = "$word" ]; then echo "$index"; return 0; fi
        index=$((index + 1))
    done
    return 1
}

trim() {
    local text=$1
    text=${text#"${text%%[![:space:]]*}"}
    printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# is_protected_name NAME: a variable that would change how this script or its tools run, never
# taken from config.env.
is_protected_name() {
    case "$1" in
        PATH | IFS | BASH_ENV | ENV | DOCKER_HOST | LD_*) return 0 ;;
        *) return 1 ;;
    esac
}

# import_config: every NAME=VALUE line of config.env into the environment, trimmed, as the ps1's
# Import-Config does; compose reads them from there, and none of them reaches a command line. A
# protected or readonly name is skipped with a warning, so it can never stop `down`.
import_config() {
    local line name
    [ -f "$config_file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*# ]] && continue
        [[ $line == *=* ]] || continue
        name=$(trim "${line%%=*}")
        [[ $name =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
        if is_protected_name "$name"; then
            err "Warning: config.env sets $name, which is ignored."
        elif ! (export "$name=x") 2>/dev/null; then
            err "Warning: config.env sets $name, which this shell cannot change; it is ignored."
        else
            export "$name=$(trim "${line#*=}")"
        fi
    done <"$config_file"
}

is_rooted_path() { [[ $1 == /* || $1 =~ ^[A-Za-z]:[\\/] ]]; }

# key_mode FILE: the permission bits of FILE, or of the file a symlink names, in octal, from GNU or
# BSD stat.
key_mode() { stat -L -c %a "$1" 2>/dev/null || stat -L -f %Lp "$1"; }

# key_is_private FILE: no bit for group or others, which OpenSSH requires of a private key. Git
# Bash's ssh does not check, and NTFS reports 0644 whatever the ACL says, so Windows skips this.
key_is_private() {
    [ -z "${MSYSTEM:-}" ] || return 0
    local mode
    mode=$(key_mode "$1") || return 1
    [ $((8#$mode & 8#077)) -eq 0 ]
}

is_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]; }

is_ssh_user() { [[ $1 =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]]; }

# is_host NAME: a host name or IPv4 address; IPv6 is refused, as scp would read its colons as the path.
is_host() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; }

# is_toml_safe TEXT: TEXT can sit inside a TOML basic string without escaping.
is_toml_safe() { [[ $1 != *[\"\\]* && $1 != *$'\n'* ]]; }

# assert_frp_settings: the config values that reach the remote commands and frps.toml are plain.
assert_frp_settings() {
    is_port "$frp_port" || fail "FRP_SERVER_PORT in config.env must be a port from 1 to 65535, not '$frp_port'"
    is_ssh_user "$ssh_user" ||
        fail "FRP_SSH_USER in config.env must be letters, digits, '.', '_' or '-', not starting with '-', not '$ssh_user'"
    is_host "$frp_server" || fail "FRP_SERVER_ADDR in config.env must be a host name or IPv4 address, not '$frp_server'"
    is_toml_safe "$frp_token" || fail "FRP_TOKEN in config.env must not contain a double quote, a backslash or a line break"
}

# shellcheck disable=SC2029 # each remote command is built client-side on purpose, as the ps1's are
remote() { ssh "${ssh_arguments[@]}" "$@" </dev/null; }

# remote_step FAILURE COMMAND: runs COMMAND on the VPS, or fails with FAILURE and the way on.
remote_step() {
    local failure=$1
    shift
    remote "$@" >/dev/null 2>&1 || fail_on_vps "$failure" $?
}

fail_on_vps() {
    fail "$1 (exit $2). Retry with './docker-compose.sh vps', or debug: ssh -i $ssh_key $ssh_user@$frp_server"
}

frps_listening() {
    local answer
    answer=$(remote "sudo ss -tln 2>/dev/null | grep -q ':$frp_port ' && echo UP" 2>/dev/null || true)
    [[ $answer == *UP* ]]
}

# write_frps_config: the server config in a private temporary file, so the token reaches the VPS
# through scp and never an argument list. The EXIT trap removes it, an interrupt included.
write_frps_config() {
    trap remove_frps_config EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    frps_config=$( (umask 077 && mktemp "${TMPDIR:-/tmp}/games-frps.XXXXXX"))
    printf 'bindPort = %s\nauth.method = "token"\nauth.token = "%s"\n' "$frp_port" "$frp_token" >"$frps_config"
}

remove_frps_config() { [ -z "${frps_config:-}" ] || rm -f "$frps_config"; }

copy_frps_config() {
    scp "${scp_arguments[@]}" -- "$frps_config" "$ssh_user@$frp_server:frp/frps.toml" </dev/null >/dev/null 2>&1 ||
        fail_on_vps "Could not copy frps.toml to $frp_server; frps was not started" $?
}

# ensure_frps [required]: provisions frps on the VPS over SSH if it isn't already running: installs
# Docker, opens the firewall, writes the token config, and starts the container. Idempotent - safe to
# call on every frp start. A frps that does not come up fails only when required, as `vps` asks.
ensure_frps() {
    [ -n "$frp_server" ] || fail "FRP_SERVER_ADDR not set in config.env"
    assert_frp_settings
    [ -f "$ssh_key" ] || fail "SSH key not found: $ssh_key"
    key_is_private "$ssh_key" ||
        fail "SSH key $ssh_key is readable by others ($(key_mode "$ssh_key")), so ssh refuses it; run: chmod 600 $ssh_key"
    ssh_arguments=(-i "$ssh_key" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -- "$ssh_user@$frp_server")
    scp_arguments=(-i "$ssh_key" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20)

    step "Checking frps on $frp_server ..."
    if frps_listening; then ok "frps already listening on :$frp_port."; return 0; fi

    step "  Installing Docker if missing..."
    remote_step "Could not install Docker on $frp_server" \
        "command -v docker >/dev/null 2>&1 || (curl -fsSL https://get.docker.com | sudo sh)"

    step "  Opening firewall ports..."
    # shellcheck disable=SC2016 # $p is expanded by the remote shell
    remote_step "Could not open the firewall ports on $frp_server" \
        'set -e; for p in 7000 25565; do sudo iptables -C INPUT -p tcp --dport $p -j ACCEPT 2>/dev/null || sudo iptables -I INPUT 1 -p tcp --dport $p -j ACCEPT; done; for p in 5520 7777 7778 7779 7780 19132 27015; do sudo iptables -C INPUT -p udp --dport $p -j ACCEPT 2>/dev/null || sudo iptables -I INPUT 1 -p udp --dport $p -j ACCEPT; done; sudo DEBIAN_FRONTEND=noninteractive apt-get install -y netfilter-persistent >/dev/null 2>&1 || true; sudo netfilter-persistent save >/dev/null 2>&1 || true'

    step "  Writing frps config and starting frps..."
    write_frps_config
    remote_step "Could not create ~/frp on $frp_server; frps was not started" "mkdir -p ~/frp"
    copy_frps_config
    remove_frps_config
    # shellcheck disable=SC2016 # $HOME is the remote user's
    remote_step "Could not start frps on $frp_server" \
        'sudo docker rm -f frps >/dev/null 2>&1; sudo docker run -d --name frps --restart unless-stopped --network host -v $HOME/frp/frps.toml:/etc/frp/frps.toml '"$frps_image"

    sleep 4
    if frps_listening; then
        ok "frps is up and listening on $frp_server:$frp_port."
    else
        err "frps not listening. Debug: ssh -i $ssh_key $ssh_user@$frp_server 'sudo docker logs frps'"
        [ "${1:-}" != required ] || exit 1
    fi
}

data_slot_url() { git config -f .gitmodules "submodule.$1.url"; }

show_data_slots() {
    local index
    for index in "${!data_slot_names[@]}"; do
        printf '%-9s %-14s %s\n' "${data_slot_names[$index]}" "${data_slot_paths[$index]}" \
            "$(data_slot_url "${data_slot_paths[$index]}" || true)"
    done
}

# split_data_source SOURCE: sets data_url and data_ref from owner/repo[@ref] or a git URL[@ref]. The
# ref follows the last @ after a URL's user@, so git@host:owner/repo@ref keeps its user.
split_data_source() {
    local rest=$1 user=""
    if [[ $rest =~ ^([A-Za-z][A-Za-z0-9+.-]*://[^/@]+@)(.*)$ || $rest =~ ^([^/@:]+@)([^/:]+:.*)$ ]]; then
        user=${BASH_REMATCH[1]}
        rest=${BASH_REMATCH[2]}
    fi
    data_ref=main
    if [[ $rest == *@* ]]; then
        data_ref=${rest##*@}
        rest=${rest%@*}
    fi
    if [[ -z $data_ref || $data_ref == -* ]]; then
        printf '\033[31m%s\033[0m\n' "A data ref must not be empty or start with '-': '$data_ref'" >&2
        exit 1
    fi
    data_url=$user$rest
    [[ $data_url == *://* || -n $user ]] || data_url="https://github.com/$data_url.git"
}

# set_data_source PATH SOURCE: SOURCE is owner/repo[@ref] or a git URL[@ref]; none means the template.
set_data_source() {
    local path=$1 source=$2 url ref=main
    if [ -z "$source" ]; then
        url=$(data_slot_url "$path")
    else
        split_data_source "$source"
        url=$data_url
        ref=$data_ref
    fi
    step "Pointing $path at $url @ $ref"
    [ -e "$path/.git" ] || git submodule update --init -- "$path" >/dev/null 2>&1 || true
    git config "submodule.$path.url" "$url"
    git -C "$path" remote set-url origin "$url"
    git -C "$path" fetch -q origin "$ref"
    git -C "$path" checkout -q FETCH_HEAD
    ok "$path now at $(git -C "$path" rev-parse --short HEAD)"
}

use_data_slot() {
    [ $# -le 2 ] || usage_error
    [[ ${2:-} != -* ]] || usage_error
    local slot index
    slot=$(lowercase "${1:-}")
    index=$(index_of "$slot" "${data_slot_names[@]}") || { err "Unknown data slot '$slot'"; usage_error; }
    set_data_source "${data_slot_paths[$index]}" "${2:-}"
}

invoke_data() {
    local subcommand
    subcommand=$(lowercase "${1:-list}")
    [ $# -eq 0 ] || shift
    case "$subcommand" in
        list)   no_options "$@"; show_data_slots ;;
        status) no_options "$@"; git submodule status ;;
        use)    use_data_slot "$@" ;;
        *)      usage_error ;;
    esac
}

choose_console() {
    local index choice
    for index in "${!console_names[@]}"; do echo "$((index + 1))) ${console_names[$index]}"; done
    read -r -p "Enter choice [1-${#console_names[@]}]: " choice || true
    if ! [[ $choice =~ ^[0-9]+$ ]] || [ "$((10#$choice))" -lt 1 ] || [ "$((10#$choice))" -gt "${#console_names[@]}" ]; then
        fail "Invalid choice."
    fi
    console_name=${console_names[$((10#$choice - 1))]}
}

enter_console() {
    [ $# -le 1 ] || usage_error
    local index
    console_name=${1:-}
    [ -n "$console_name" ] || choose_console
    index=$(index_of "$(lowercase "$console_name")" "${console_names[@]}") ||
        { err "Unknown console '$console_name'"; usage_error; }
    step "Attaching to $console_name... (Ctrl+P, Ctrl+Q to detach)"
    docker attach "${console_containers[$index]}"
}

invoke_down() {
    no_options "$@"
    step "Stopping everything..."
    "${compose[@]}" --profile "*" down
}

# select_games NAMES...: the lowercased NAMES into `selected`, or the usage when one is no game.
select_games() {
    local name unknown=()
    selected=()
    for name in "$@"; do
        name=$(lowercase "$name")
        selected+=("$name")
        index_of "$name" "${games[@]}" >/dev/null || unknown+=("$name")
    done
    if [ ${#unknown[@]} -gt 0 ]; then
        err "Unknown server(s): $(join_by ', ' "${unknown[@]}")"
        usage_error
    fi
}

join_by() {
    local separator=$1 first=$2
    shift 2
    printf '%s' "$first" "${@/#/$separator}"
}

# Every container is created stopped, so a game starts only when asked to; the tunnel runs, since
# every game shares its network namespace.
invoke_create() {
    local name profile_arguments
    select_games "$@"
    if [ "$tunnel" = frp ]; then ensure_frps; fi

    step "Creating game containers (stopped); starting $tunnel + sync..."
    "${compose[@]}" --profile "*" create
    "${compose[@]}" --profile "$tunnel" up -d

    if [ ${#selected[@]} -gt 0 ]; then
        profile_arguments=(--profile "$tunnel")
        for name in "${selected[@]}"; do profile_arguments+=(--profile "$name"); done
        step "Starting: $(join_by ', ' "${selected[@]}")"
        "${compose[@]}" "${profile_arguments[@]}" up -d
    fi

    ok "$tunnel + sync running; games are in Docker Desktop ready to start."
}

cd "$here"
mkdir -p mc_data

import_config
# The compose file has no `name:`, so a set variable, config.env's included, would rename the project.
unset COMPOSE_PROJECT_NAME
tunnel=$(lowercase "${TUNNEL:-playit}")
export TUNNEL=$tunnel

frp_server=${FRP_SERVER_ADDR:-}
frp_port=${FRP_SERVER_PORT:-7000}
frp_token=${FRP_TOKEN:-}
ssh_user=${FRP_SSH_USER:-ubuntu}
ssh_key=${FRP_SSH_KEY:-vps/ssh-key}
is_rooted_path "$ssh_key" || ssh_key="$here/$ssh_key"

command=$(lowercase "${1-}")
case "$command" in
    help)    shift; no_options "$@"; usage ;;
    data)    shift; invoke_data "$@" ;;
    console) shift; enter_console "$@" ;;
    vps)     shift; no_options "$@"; ensure_frps required ;;
    down)    shift; invoke_down "$@" ;;
    logs)    shift; no_options "$@"; "${compose[@]}" --profile "*" logs -f ;;
    *)       invoke_create "$@" ;;
esac
