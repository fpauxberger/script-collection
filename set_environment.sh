#!/usr/bin/env bash
#
# Mount NAS shares. Server, shares, mountpoints, credentials and mount
# options all come from the config file; nothing is hardcoded in here.
# Needs only bash, iproute2, coreutils and cifs-utils.
#
# TODO:
# - VLAN to home
# - Not at home: start VPN, then mount

set -uo pipefail

usage() {
  cat <<USAGE
Usage: ${0##*/} [options]
  -c FILE  config file (default: conf/environment.yml next to the script)
  -p NAME  NAS profile from the config (default: default_profile there)
  -v       verbose output
  -d       dry run: show the mount commands without executing them
  -h       this help
USAGE
}

log()  { (( verbose )) && echo "$@"; return 0; }
warn() { echo "Warning: $*" >&2; }
die()  { echo "Error: $*" >&2; exit 1; }

# --- Options ----------------------------------------------------------------

verbose=0 dry_run=0 profile=
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config_file=$script_dir/conf/environment.yml

while getopts "c:p:vdh" option; do
  case $option in
    c) config_file=$OPTARG ;;
    p) profile=$OPTARG ;;
    v) verbose=1 ;;
    d) dry_run=1 ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

# --- Config parser ----------------------------------------------------------
# Reads nested "key: value" maps into cfg["parent.child.key"]. Values are
# stored as data and never evaluated by the shell.

declare -A cfg=()
cfg_order=()                    # keys in file order

parse_config() {
  local file=$1 line n=0 indent key rest value path k
  local -a stack_key=() stack_indent=()
  local re_line='^([[:space:]]*)([A-Za-z0-9_-]+):[[:space:]]*(.*)$'
  local re_dq='^"([^"]*)"[[:space:]]*(#.*)?$'
  local re_sq="^'([^']*)'[[:space:]]*(#.*)?\$"

  while IFS= read -r line || [[ -n $line ]]; do
    (( ++n ))
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue          # blank or comment
    [[ $line =~ $re_line ]] || die "$file:$n: cannot parse: $line"
    indent=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]} rest=${BASH_REMATCH[3]}
    [[ $indent != *$'\t'* ]] || die "$file:$n: tabs are not allowed for indentation"
    indent=${#indent}

    # leave maps that this line is no longer part of
    while (( ${#stack_indent[@]} )) && (( indent <= stack_indent[-1] )); do
      unset 'stack_indent[-1]' 'stack_key[-1]'
    done

    if [[ -z $rest || $rest == \#* ]]; then                   # "key:" opens a map
      stack_indent+=("$indent") stack_key+=("$key")
      continue
    fi

    if   [[ $rest =~ $re_dq ]]; then value=${BASH_REMATCH[1]}
    elif [[ $rest =~ $re_sq ]]; then value=${BASH_REMATCH[1]}
    else
      value=${rest%%[[:space:]]#*}                            # drop " # comment"
      value=${value%"${value##*[![:space:]]}"}                # trim trailing blanks
    fi

    path=
    for k in "${stack_key[@]}"; do path+=$k.; done
    path+=$key
    [[ -n ${cfg[$path]+set} ]] || cfg_order+=("$path")
    cfg[$path]=$value
  done <"$file"
}

# Names directly below a map, in file order: cfg_children nas.prod.shares
cfg_children() {
  local prefix=$1. key name
  local -A seen=()
  for key in "${cfg_order[@]}"; do
    [[ $key == "$prefix"* ]] || continue
    name=${key#"$prefix"}
    name=${name%%.*}
    [[ -n ${seen[$name]+set} ]] && continue
    seen[$name]=1
    echo "$name"
  done
}

# Fail with a clear message if a setting is missing or empty
require() {
  local key
  for key in "$@"; do
    [[ -n ${cfg[$key]:-} ]] || die "missing setting '$key' in $config_file"
  done
}

# --- Load and validate the config -------------------------------------------

[[ -r $config_file ]] || die "cannot read $config_file"
parse_config "$config_file"

# The file holds a password, so it should not be readable by others
mode=$(stat -c %a "$config_file")
[[ ${mode: -2} == 00 ]] || warn "$config_file is readable by others, run: chmod 600 $config_file"

if [[ -z $profile ]]; then
  require default_profile
  profile=${cfg[default_profile]}
fi
base=nas.$profile
require network.probe_host network.smb_port network.timeout local.uid local.gid \
        "$base.server" "$base.user" "$base.password" "$base.smb_version"

mapfile -t share_names < <(cfg_children "$base.shares")
(( ${#share_names[@]} )) || die "no shares defined under $base.shares"
for name in "${share_names[@]}"; do
  require "$base.shares.$name.share" "$base.shares.$name.mountpoint"
done

server=${cfg[$base.server]}

if (( verbose )); then
  echo "--- Configuration ($config_file, profile '$profile') ---"
  for key in "${cfg_order[@]}"; do
    if [[ $key == *.password ]]; then echo "  $key: ********"; else echo "  $key: ${cfg[$key]}"; fi
  done
  echo "---"
fi

# --- Network ----------------------------------------------------------------

# Which interface and address would we use to reach the outside world?
route=$(ip -4 route get "${cfg[network.probe_host]}" 2>/dev/null) ||
  die "there seems to be no network connection"
read -r device my_ip < <(awk '{ for (i = 1; i < NF; i++) {
    if ($i == "dev") d = $(i + 1); if ($i == "src") s = $(i + 1) } print d, s }' <<<"$route")

if   [[ -d /sys/class/net/$device/wireless ]]; then kind="Wi-Fi"
elif [[ -e /sys/class/net/$device/device ]];   then kind="LAN"
else                                                kind="virtual network"
fi
echo "Connected via $kind ($device), my IP is $my_ip."

# At home = the NAS answers on its SMB port
if ! timeout "${cfg[network.timeout]}" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ \
       "$server" "${cfg[network.smb_port]}" 2>/dev/null; then
  die "$server does not answer on port ${cfg[network.smb_port]}. Not at home? VPN is not handled by this script."
fi
log "$server is reachable."

# --- Mount ------------------------------------------------------------------

# Credentials go through a private temp file: not visible in the process list
# or sudo log, and any character is allowed in the password.
if (( dry_run )); then
  credentials="<temporary credentials file>"
else
  credentials=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/nas-cred.XXXXXX") || die "mktemp failed"
  trap 'rm -f -- "$credentials"' EXIT
  printf 'username=%s\npassword=%s\n' "${cfg[$base.user]}" "${cfg[$base.password]}" >"$credentials"
fi

options=credentials=$credentials,uid=${cfg[local.uid]},gid=${cfg[local.gid]},vers=${cfg[$base.smb_version]}
[[ -n ${cfg[$base.mount_options]:-} ]] && options+=,${cfg[$base.mount_options]}

failed=0
for name in "${share_names[@]}"; do
  share=${cfg[$base.shares.$name.share]}
  remote=//$server/${share#/}
  target=${cfg[$base.shares.$name.mountpoint]}
  target=${target/#\~/$HOME}

  if (( dry_run )); then
    echo "sudo mount -t cifs -o '$options' '$remote' '$target'"
  elif mountpoint -q "$target"; then
    log "Already mounted: $target"
  else
    log "Mounting $remote on $target"
    if ! { { mkdir -p -- "$target" 2>/dev/null || sudo mkdir -p -- "$target"; } &&
           sudo mount -t cifs -o "$options" "$remote" "$target"; }; then
      echo "Unable to mount $remote on $target" >&2
      failed=1
    fi
  fi
done

if (( verbose && ! dry_run )); then
  echo "Mounted CIFS shares:"
  findmnt -t cifs
fi

exit "$failed"
