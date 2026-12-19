#!/usr/bin/env bash
#
# Mount NAS shares. Server, shares, mountpoints, credentials and mount
# options all come from the config file; nothing is hardcoded in here.
# Required programs are checked at startup (see check_programs below).
#
# TODO:
# - VLAN to home
# - Not at home: start VPN, then mount

set -uo pipefail

# Admin tools often live in sbin directories that normal users lack in PATH
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin

usage() {
  cat <<USAGE
Usage: ${0##*/} [options]
  -c FILE  config file (default: conf/environment.yml next to the script)
  -p NAME  NAS profile from the config (default: default_profile there)
  -v       verbose output
  -d       dry run: show the mount commands without executing them
  -s       store the NAS password in the desktop keyring and exit
  -h       this help
USAGE
}

log()  { (( verbose )) && echo "$@"; return 0; }
warn() { echo "Warning: $*" >&2; }
die()  { echo "Error: $*" >&2; exit 1; }

# --- Options ----------------------------------------------------------------

verbose=0 dry_run=0 store_secret=0 profile=
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config_file=$script_dir/conf/environment.yml

while getopts "c:p:vdsh" option; do
  case $option in
    c) config_file=$OPTARG ;;
    p) profile=$OPTARG ;;
    v) verbose=1 ;;
    d) dry_run=1 ;;
    s) store_secret=1 ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

# --- Required programs ------------------------------------------------------

(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )) ||
  die "bash 4.3 or newer is required (found $BASH_VERSION)"

# program -> package that provides it (Debian/Ubuntu names; other
# distributions may name them differently)
declare -A package_of=(
  [ip]=iproute2          [awk]=gawk            [timeout]=coreutils
  [stat]=coreutils       [mktemp]=coreutils    [mkdir]=coreutils
  [chown]=coreutils      [sleep]=coreutils     [getent]=libc-bin
  [rm]=coreutils         [mountpoint]=util-linux [findmnt]=util-linux
  [sudo]=sudo            [mount.cifs]=cifs-utils
  [secret-tool]=libsecret-tools
)

# Exit with a list of the missing programs and their packages
check_programs() {
  local program package
  local -a missing=() packages=()
  local -A seen=()
  for program in "$@"; do
    command -v "$program" >/dev/null 2>&1 && continue
    package=${package_of[$program]:-$program}
    missing+=("$program (package: $package)")
    [[ -n ${seen[$package]+set} ]] && continue
    seen[$package]=1
    packages+=("$package")
  done
  (( ${#missing[@]} )) || return 0
  {
    echo "Error: required program(s) not found:"
    printf '  - %s\n' "${missing[@]}"
    echo "Install them, for example: sudo apt install ${packages[*]}"
  } >&2
  exit 1
}

if (( ! store_secret )); then
  required_programs=(ip awk timeout stat mktemp mkdir chown sleep getent rm mountpoint sudo mount.cifs)
  (( verbose && ! dry_run )) && required_programs+=(findmnt)
  check_programs "${required_programs[@]}"
  log "All required programs are installed."
fi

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

if [[ -z $profile ]]; then
  require default_profile
  profile=${cfg[default_profile]}
fi
base=nas.$profile
require "$base.user"
nas_user=${cfg[$base.user]}

# The password comes from the desktop keyring (keyring_service) or, as a
# fallback, from the config file itself.
keyring_service=${cfg[$base.keyring_service]:-}
if [[ -n $keyring_service ]]; then
  check_programs secret-tool
elif [[ -n ${cfg[$base.password]:-} ]]; then
  mode=$(stat -c %a "$config_file")
  [[ ${mode: -2} == 00 ]] || warn "$config_file holds a password and is readable by others, run: chmod 600 $config_file"
else
  die "set $base.keyring_service (or $base.password) in $config_file"
fi

if (( store_secret )); then
  [[ -n $keyring_service ]] || die "-s needs $base.keyring_service in $config_file"
  echo "Enter the NAS password for '$nas_user' (profile '$profile'):"
  exec secret-tool store --label="NAS $profile ($nas_user)" service "$keyring_service" user "$nas_user"
fi

# A setting of the profile wins over the same setting in "defaults"
setting() {
  if [[ -n ${cfg[$base.$1]+set} ]]; then echo "${cfg[$base.$1]}"; else echo "${cfg[defaults.$1]-}"; fi
}
for name in smb_version smb_port timeout retries; do
  [[ -n $(setting "$name") ]] || die "missing setting '$name' in $base or in defaults of $config_file"
done
smb_version=$(setting smb_version)
smb_port=$(setting smb_port)
timeout_s=$(setting timeout)
retries=$(setting retries)
mount_options=$(setting mount_options)       # may be empty
require local.uid local.gid "$base.server"

mapfile -t share_names < <(cfg_children "$base.shares")
(( ${#share_names[@]} )) || die "no shares defined under $base.shares"
declare -A share_of=() mountdir=()   # share name -> NAS share / local mountpoint
for name in "${share_names[@]}"; do
  if [[ -n ${cfg[$base.shares.$name]+set} ]]; then
    # short form "name: share": mounted on <mount_root>/<name>
    share_of[$name]=${cfg[$base.shares.$name]}
    require "$base.mount_root"
    mountdir[$name]=${cfg[$base.mount_root]}/$name
  else
    # long form with its own "share:" and optional "mountpoint:"
    require "$base.shares.$name.share"
    share_of[$name]=${cfg[$base.shares.$name.share]}
    if [[ -n ${cfg[$base.shares.$name.mountpoint]:-} ]]; then
      mountdir[$name]=${cfg[$base.shares.$name.mountpoint]}
    else
      require "$base.mount_root"
      mountdir[$name]=${cfg[$base.mount_root]}/$name
    fi
  fi
  mountdir[$name]=${mountdir[$name]/#\~/$HOME}
done

# All local mountpoints must exist before we touch the network. Missing ones
# are only created after asking the user.
create_dir() {
  local dir=$1
  mkdir -p -- "$dir" 2>/dev/null && return 0
  echo "Creating $dir needs administrator rights."
  sudo mkdir -p -- "$dir" && sudo chown "${cfg[local.uid]}:${cfg[local.gid]}" -- "$dir"
}

not_created=()
for name in "${share_names[@]}"; do
  dir=${mountdir[$name]}
  [[ -d $dir ]] && continue

  if [[ -e $dir ]]; then
    echo "Error: the local mountpoint for share '$name' is not a directory: $dir" >&2
    not_created+=("$dir")
  elif (( dry_run )); then
    echo "Dry run: would ask whether to create $dir (share '$name')"
  elif [[ ! -t 0 ]]; then
    echo "Error: the local mountpoint for share '$name' does not exist: $dir" >&2
    not_created+=("$dir")
  else
    answer=
    read -r -p "The local mountpoint for share '$name' does not exist: $dir
Create it? [y/N] " answer
    case ${answer,,} in
      y|yes) create_dir "$dir" || { echo "Error: could not create $dir" >&2; not_created+=("$dir"); } ;;
      *)     echo "Not creating $dir." >&2; not_created+=("$dir") ;;
    esac
  fi
done
if (( ${#not_created[@]} )); then
  printf 'Cannot continue without these mountpoints. Create them with: mkdir -p' >&2
  printf ' %q' "${not_created[@]}" >&2
  echo >&2
  exit 1
fi
log "All local mountpoints exist."

server=${cfg[$base.server]}

if (( verbose )); then
  echo "--- Configuration ($config_file, profile '$profile') ---"
  for key in "${cfg_order[@]}"; do
    if [[ $key == *.password ]]; then echo "  $key: ********"; else echo "  $key: ${cfg[$key]}"; fi
  done
  echo "---"
fi

# --- Network ----------------------------------------------------------------

# 1. Can the name be resolved? (fails when away from home or DNS/VPN is down)
nas_ip=$(getent ahostsv4 "$server" | awk 'NR == 1 { print $1 }')
[[ -n $nas_ip ]] || die "cannot resolve '$server'. Not at home? VPN is not handled by this script."

# 2. Which interface and address would we use to reach it?
route=$(ip -4 route get "$nas_ip" 2>/dev/null) || die "no network route to $server ($nas_ip)"
read -r device my_ip < <(awk '{ for (i = 1; i < NF; i++) {
    if ($i == "dev") d = $(i + 1); if ($i == "src") s = $(i + 1) } print d, s }' <<<"$route")

if   [[ -d /sys/class/net/$device/wireless ]]; then kind="Wi-Fi"
elif [[ -e /sys/class/net/$device/device ]];   then kind="LAN"
else                                                kind="virtual network"
fi
echo "Connected via $kind ($device), my IP is $my_ip."

# 3. Does the SMB service answer? (more reliable than ping, which is often blocked)
reachable=0
for (( attempt = 1; attempt <= retries; attempt++ )); do
  if timeout "$timeout_s" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$nas_ip" "$smb_port" 2>/dev/null; then
    reachable=1
    break
  fi
  log "Attempt $attempt of $retries: $server ($nas_ip) does not answer on port $smb_port."
  (( attempt < retries )) && sleep "$timeout_s"
done
(( reachable )) || die "$server ($nas_ip) does not answer on port $smb_port."
log "$server ($nas_ip) is reachable."

# --- Mount ------------------------------------------------------------------

# Credentials go through a private temp file: not visible in the process list
# or sudo log, and any character is allowed in the password.
if (( dry_run )); then
  credentials="<temporary credentials file>"
else
  if [[ -n $keyring_service ]]; then
    log "Reading the password from the keyring."
    password=$(secret-tool lookup service "$keyring_service" user "$nas_user") && [[ -n $password ]] ||
      die "no password found in the keyring, store it with: ${0##*/} -s -p $profile"
  else
    password=${cfg[$base.password]}
  fi
  credentials=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/nas-cred.XXXXXX") || die "mktemp failed"
  trap 'rm -f -- "$credentials"' EXIT
  printf 'username=%s\npassword=%s\n' "$nas_user" "$password" >"$credentials"
  unset password
fi

options=credentials=$credentials,uid=${cfg[local.uid]},gid=${cfg[local.gid]},vers=$smb_version
[[ -n $mount_options ]] && options+=,$mount_options

failed=0
for name in "${share_names[@]}"; do
  share=${share_of[$name]}
  remote=//$server/${share#/}
  target=${mountdir[$name]}

  if (( dry_run )); then
    echo "sudo mount -t cifs -o '$options' '$remote' '$target'"
  elif mountpoint -q "$target"; then
    log "Already mounted: $target"
  else
    log "Mounting $remote on $target"
    if ! sudo mount -t cifs -o "$options" "$remote" "$target"; then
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
