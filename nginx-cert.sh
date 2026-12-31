#!/bin/bash
# =============================================================================
# nginx-cert
# Puts home lab services behind Nginx with HTTPS, using certificates signed by
# your own certificate authority (CA)
# https://github.com/Slade-Bennett/Nginx-Cert-Provisioner
# =============================================================================
set -uo pipefail

VERSION="3.0.0"
APP="nginx-cert"

# Dates and patterns must not depend on the language of the system, and cron
# and sudo may leave out the folder that nginx is in
export LC_ALL=C
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
umask 022
# A * in a list or a certificate is never a file name
set -f

# Prefix for every path, so that the tests can run without root in a temp folder
ROOT="${NGINX_CERT_ROOT:-}"

CONF_FILE="$ROOT/etc/nginx-cert.conf"
STATE_DIR="$ROOT/var/lib/nginx-cert"
BACKUP_DIR="$ROOT/var/backups/nginx-cert"
UNIT_DIR="$ROOT/etc/systemd/system"
LOCK_FILE="$ROOT/run/lock/nginx-cert.lock"
INSTALL_PATH="$ROOT/usr/local/bin/nginx-cert"
TXN="$STATE_DIR/pending"

# Defaults. Change them in /etc/nginx-cert.conf, not here.
CA_DIR="/etc/local-ca"
SITES_AVAILABLE="/etc/nginx/sites-available"
SITES_ENABLED="/etc/nginx/sites-enabled"
DAYS_VALID=825
RENEW_DAYS=30
CA_DAYS=3650
KEY_TYPE="ec"
COUNTRY="US"
STATE="Homelab"
ORG="Homelab"
MAX_UPLOAD="0"
HSTS="yes"

# -----------------------------------------------------------------------------
# Output
# -----------------------------------------------------------------------------

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
[[ -t 1 && -t 2 ]] || RED='' GREEN='' YELLOW='' NC=''

say()  { printf '%s\n' "$*"; }
good() { printf "${GREEN}%s${NC}\n" "$*"; }
warn() { printf "${YELLOW}Warning: %s${NC}\n" "$*" >&2; }
err()  { printf "${RED}Error: %s${NC}\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    cat <<USAGE
$APP $VERSION: HTTPS for home lab services, with Nginx and your own CA

Usage:
  $APP <name> <target> [--san <names>]
  $APP --file <list>
  $APP --list
  $APP --renew [name...]
  $APP --renew-ca
  $APP --schedule [on|off|status]

Set up sites:
  <name>               What you type in the browser, such as uptimekuma.lan
  <target>             Where the service runs, such as 10.0.0.50:3001
      --san <names>    Extra names or IP addresses, separated by commas
  -f, --file <list>    Set up every site in a file. Each line has a name, a
                       target and, if needed, extra names. "-" reads stdin.
  Without any options it asks for the name and the target.

Look after them:
  -l, --list           Show every certificate and when it expires
      --renew          Renew the certificates that expire within $RENEW_DAYS days, or
                       the ones you name. Your Nginx configs are not touched.
      --renew-ca       Give the CA a new end date. Existing sites keep working.
      --schedule       Check for certificates to renew every day

Options:
  -n, --dry-run        Show what would happen, change nothing
  -y, --yes            Don't ask, also when that replaces an existing site
  -V, --version        Show the version
  -h, --help           Show this help

Settings go in /etc/nginx-cert.conf.
USAGE
}

usage_error() {
    err "$1"
    say "Run \"$APP --help\" to see the options." >&2
    exit 2
}

# Returns 0 for yes, 1 for no, 2 when there is nobody to ask
ask() {
    local answer
    [[ "$YES" == true ]] && return 0
    [[ -t 0 ]] || return 2
    read -rp "$1 [y/N]: " answer || return 1
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------

# Read, not sourced: a typo gives a clear message instead of running as code
load_settings() {
    local line key value n=0
    if [[ -e "$CONF_FILE" ]]; then
        [[ -r "$CONF_FILE" && -f "$CONF_FILE" ]] || die "Can't read $CONF_FILE"
        while IFS= read -r line || [[ -n "$line" ]]; do
            n=$((n + 1))
            line="${line//$'\r'/}"
            [[ "$n" -eq 1 ]] && line="${line#$'\xef\xbb\xbf'}"
            [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
            [[ "$line" =~ ^[[:space:]]*([A-Za-z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]] ||
                die "$CONF_FILE line $n is not in the form SETTING=\"value\": $line"
            key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
            if [[ "$value" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ || "$value" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
                value="${BASH_REMATCH[1]}"
            else
                [[ "$value" == *[\"\']* ]] && die "$CONF_FILE line $n has a quote without its pair: $line"
                value="${value%%[[:space:]]#*}"
                value="${value%"${value##*[![:space:]]}"}"
            fi
            case "$key" in
                CA_DIR|SITES_AVAILABLE|SITES_ENABLED|DAYS_VALID|RENEW_DAYS|CA_DAYS|KEY_TYPE|COUNTRY|STATE|ORG|MAX_UPLOAD|HSTS)
                    printf -v "$key" '%s' "$value" ;;
                *) die "$CONF_FILE line $n has an unknown setting: $key" ;;
            esac
        done < "$CONF_FILE"
    fi

    for key in CA_DIR SITES_AVAILABLE SITES_ENABLED; do
        [[ "${!key}" =~ ^/[A-Za-z0-9._/-]*[A-Za-z0-9._-]/?$ ]] ||
            die "$key must be a full path without spaces or symbols, not \"${!key}\" ($CONF_FILE)"
        value="${!key}"
        printf -v "$key" '%s' "$ROOT${value%/}"
    done
    for key in DAYS_VALID RENEW_DAYS CA_DAYS; do
        [[ "${!key}" =~ ^0*[1-9][0-9]{0,4}$ ]] || die "$key must be a whole number of days, not \"${!key}\" ($CONF_FILE)"
        value="${!key}"
        printf -v "$key" '%d' "$((10#$value))"
    done
    [[ "$DAYS_VALID" -le 825 ]] || die "DAYS_VALID can't be more than 825. Apple devices reject longer certificates ($CONF_FILE)"
    [[ "$RENEW_DAYS" -lt "$DAYS_VALID" ]] || die "RENEW_DAYS must be less than DAYS_VALID ($CONF_FILE)"
    [[ "$KEY_TYPE" == ec || "$KEY_TYPE" == rsa ]] || die "KEY_TYPE must be ec or rsa, not \"$KEY_TYPE\" ($CONF_FILE)"
    [[ "$COUNTRY" =~ ^([A-Za-z]{2})?$ ]] || die "COUNTRY must be a two-letter code such as US ($CONF_FILE)"
    [[ "${#STATE}" -le 128 && "${#ORG}" -le 64 ]] || die "STATE or ORG is too long ($CONF_FILE)"
    [[ "$MAX_UPLOAD" =~ ^[0-9]+[kKmMgG]?$ ]] || die "MAX_UPLOAD must be a size such as 500m or 10g, or 0 for no limit ($CONF_FILE)"
    [[ "$HSTS" == yes || "$HSTS" == no ]] || die "HSTS must be yes or no ($CONF_FILE)"

    ISSUED_DIR="$CA_DIR/issued"
    CA_CRT="$CA_DIR/rootCA.crt"
    CA_KEY="$CA_DIR/private/rootCA.key"
}

# -----------------------------------------------------------------------------
# Checking what the user typed. On a problem these set ERR and return 1.
# -----------------------------------------------------------------------------

ERR=""

is_ipv4() {
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    [[ "$1" =~ ^$o\.$o\.$o\.$o$ ]]
}

# Puts the cleaned-up name in NAME
clean_name() {
    local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?' host
    NAME="${1,,}"
    NAME="${NAME%.}"
    if [[ "$NAME" == *://* ]]; then
        host="${NAME#*://}"; host="${host%%[/:]*}"
        ERR="\"$1\" is an address. Use only the name: $host"
    elif [[ "$NAME" == *'*'* ]]; then
        ERR="\"$1\" is a wildcard, which is not supported. List each name instead"
    elif [[ "$NAME" == *:* || "$NAME" == */* ]]; then
        ERR="\"$1\" is not a name. Leave out the port and anything after a slash"
    elif [[ "$NAME" =~ ^[0-9.]+$ ]]; then
        ERR="\"$1\" is not a name. IP addresses can only be extra names (--san)"
    elif [[ "${#NAME}" -gt 253 || ! "$NAME" =~ ^$label(\.$label)*$ ]]; then
        ERR="\"$1\" is not a valid name. Use letters, digits, hyphens and dots, such as uptimekuma.lan"
    else
        return 0
    fi
    return 1
}

# Puts the cleaned-up target in TARGET, and its parts in T_SCHEME, T_HOST, T_PORT
clean_target() {
    local t="$1" host='([A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:.]+\])'
    T_SCHEME="http"
    if [[ "$t" =~ ^([Hh][Tt][Tt][Pp][Ss]?)://(.*)$ ]]; then
        T_SCHEME="${BASH_REMATCH[1],,}"
        t="${BASH_REMATCH[2]}"
    elif [[ "$t" == *://* ]]; then
        ERR="target \"$1\" must start with http:// or https://, or have neither"
        return 1
    fi
    t="${t%/}"
    if [[ "$t" == */* ]]; then
        ERR="target \"$1\" has a path. Use only the address and port: ${t%%/*}"
        return 1
    fi
    if [[ ! "$t" =~ ^$host(:([0-9]+))?$ ]]; then
        ERR="target \"$1\" is not valid. Use an address and port, such as 10.0.0.50:3001"
        return 1
    fi
    T_HOST="${BASH_REMATCH[1]}" T_PORT="${BASH_REMATCH[4]}"
    if [[ "$T_HOST" =~ ^[0-9.]+$ ]] && ! is_ipv4 "$T_HOST"; then
        ERR="target \"$1\" has an invalid IP address"
        return 1
    fi
    if [[ -n "$T_PORT" ]] && { [[ "${#T_PORT}" -gt 5 ]] || (( 10#$T_PORT < 1 || 10#$T_PORT > 65535 )); }; then
        ERR="target \"$1\" has an invalid port. Ports go from 1 to 65535"
        return 1
    fi
    TARGET="$T_SCHEME://$T_HOST"
    if [[ -n "$T_PORT" ]]; then
        T_PORT=$((10#$T_PORT))
        TARGET+=":$T_PORT"
    elif [[ "$T_SCHEME" == https ]]; then
        T_PORT=443
    else
        T_PORT=80
    fi
}

# The sites to set up, one entry in each array per site
S_NAME=() S_TARGET=() S_NAMES=() S_STATE=() S_WHY=() S_LINK=()
declare -A USED=()

# add_site <name> <target> <extra names>. S_NAMES gets all names, main one first.
add_site() {
    local main names item
    local -a extra
    clean_name "$1" || return 1
    main="$NAME"
    [[ -n "$2" ]] || { ERR="$main has no target. Add where it runs, such as 10.0.0.50:3001"; return 1; }
    clean_target "$2" || return 1

    names=" $main "
    read -ra extra <<< "${3//[,$'\r\n\t']/ }"
    for item in "${extra[@]}"; do
        if ! is_ipv4 "$item"; then
            if [[ "$item" =~ ^[0-9.]+$ ]]; then ERR="\"$item\" is not a valid IP address"; return 1; fi
            if [[ "$item" == *:*:* ]]; then ERR="\"$item\": IPv6 addresses are not supported as extra names"; return 1; fi
            clean_name "$item" || return 1
            item="$NAME"
        fi
        [[ "$names" == *" $item "* ]] || names+="$item "
    done
    names="${names# }"; names="${names% }"

    if [[ " $names " == *" ${T_HOST,,} "* ]] && ! is_ipv4 "$T_HOST"; then
        ERR="$main points to itself, which would loop forever. Use the IP address of the service as the target"
        return 1
    fi
    for item in $names; do
        [[ -z "${USED[$item]:-}" ]] || { ERR="\"$item\" is used more than once"; return 1; }
    done
    for item in $names; do USED[$item]=1; done
    S_NAME+=("$main") S_TARGET+=("$TARGET") S_NAMES+=("$names") S_STATE+=("") S_WHY+=("")
}

read_list() {
    local file="$1" label="$1" line n=0 bad=0 name target extra
    if [[ "$file" == - ]]; then
        file=/dev/stdin label="the list"
    else
        [[ -e "$file" ]] || die "There is no file called $file"
        [[ ! -d "$file" ]] || die "$file is a folder, not a list"
        [[ -r "$file" ]] || die "Can't read $file"
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line//$'\r'/}"
        [[ "$n" -eq 1 ]] && line="${line#$'\xef\xbb\xbf'}"
        line="${line%%#*}"
        name="" target="" extra=""
        read -r name target extra <<< "$line"
        [[ -n "$name" ]] || continue
        if ! add_site "$name" "$target" "$extra"; then
            err "$label line $n: $ERR"
            bad=$((bad + 1))
        fi
    done < "$file"
    if [[ "$bad" -gt 0 ]]; then
        case "$file" in
            *.yml|*.yaml|*.csv|*.json)
                say "The list is plain text. Each line is: name target extra-names" >&2 ;;
        esac
        die "Nothing was changed. Fix the lines above and run it again."
    fi
    [[ ${#S_NAME[@]} -gt 0 ]] || die "$label has no sites in it"
}

ask_for_site() {
    local name target extra
    while true; do
        read -rp "Name to use in the browser (such as uptimekuma.lan): " name || { echo; exit 1; }
        name="${name//[[:space:]]/}"
        clean_name "$name" && break
        err "$ERR"
    done
    while true; do
        read -rp "Where the service runs (such as 10.0.0.50:3001): " target || { echo; exit 1; }
        target="${target//[[:space:]]/}"
        clean_target "$target" && break
        err "$ERR"
    done
    while true; do
        read -rp "Extra names, separated by commas (Enter for none): " extra || { echo; exit 1; }
        add_site "$name" "$target" "$extra" && break
        err "$ERR"
    done
}

# Lets go of the lock while waiting for an answer, so that a forgotten question
# can't block the daily renewal
ask_unlocked() {
    local rc
    flock -u 9
    ask "$1"
    rc=$?
    flock -w 10 9 || die "Another $APP is running. Try again when it is done."
    [[ ! -s "$TXN/journal" ]] || die "Another run was cut off in the meantime. Run this again."
    return "$rc"
}

# -----------------------------------------------------------------------------
# All or nothing: every change is written down first, with a copy of what was
# there. If anything fails, or the run is cut off, it is all put back.
# -----------------------------------------------------------------------------

TXN_N=0
RELOADED=false
RECOVERING=false
LOCKED=false
WORK=""

take_lock() {
    mkdir -p "${LOCK_FILE%/*}" 2>/dev/null
    exec 9>>"$LOCK_FILE" || die "Can't open $LOCK_FILE"
    flock -w 10 9 || die "Another $APP is running. Try again when it is done."
    if [[ -s "$TXN/journal" ]]; then
        warn "An earlier run was cut off. Putting things back the way they were first."
        RELOADED=true RECOVERING=true
        txn_rollback || exit 1
        RECOVERING=false
    fi
    LOCKED=true
}

txn_begin() {
    rm -rf "${TXN:?}"
    if ! { mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" && mkdir -p "$TXN/old" "$TXN/new" && : > "$TXN/journal"; }; then
        die "Can't write to $STATE_DIR"
    fi
    TXN_N=0
}

# txn_save <path>...: writes down how to undo changes to these paths. It is on the
# disk before the first change, so that a power cut can't come in between.
txn_save() {
    local path
    local -a files=("$TXN/journal")
    for path in "$@"; do
        TXN_N=$((TXN_N + 1))
        if [[ -e "$path" || -L "$path" ]]; then
            cp -a -- "$path" "$TXN/old/$TXN_N" && printf 'restore\t%s\t%s\n' "$TXN_N" "$path" >> "$TXN/journal" || return 1
            [[ -L "$path" ]] || files+=("$TXN/old/$TXN_N")
        else
            printf 'remove\t-\t%s\n' "$path" >> "$TXN/journal" || return 1
        fi
    done
    sync -- "${files[@]}" 2>/dev/null
    return 0
}

txn_mkdir() {
    [[ -d "$1" ]] && return 0
    printf 'rmdir\t-\t%s\n' "$1" >> "$TXN/journal" && mkdir -p -- "$1"
}

# Where a file really is, in case it is a link
real_file() { if [[ -L "$1" ]]; then readlink -f -- "$1"; else printf '%s' "$1"; fi; }

# txn_put <new file> <saved destination> <mode if it is new>. The destination is
# never half written, and keeps its owner and mode.
txn_put() {
    local dst="$2"
    [[ -n "$dst" && ! -d "$dst" ]] || { err "$2 is not a normal file"; return 1; }
    (umask 077; cp -- "$1" "$dst.$APP-new") || return 1
    if [[ -e "$dst" ]]; then
        chown --reference="$dst" -- "$dst.$APP-new" && chmod --reference="$dst" -- "$dst.$APP-new" || return 1
    else
        chmod "$3" "$dst.$APP-new" || return 1
    fi
    mv -fT -- "$dst.$APP-new" "$dst"
}

# After a cut-off run, a config may have been edited by hand before the next one
save_edits() { # <path>
    local copy
    [[ "$RECOVERING" == true && "$1" == "$SITES_AVAILABLE"/* && -f "$1" ]] || return 0
    copy="$BACKUP_DIR/${1##*/}.before-undo.$(date +%Y%m%d-%H%M%S)"
    (umask 077; mkdir -p "$BACKUP_DIR") && cp -L -- "$1" "$copy" && say "The current config of ${1##*/} is saved as $copy" >&2
}

txn_rollback() {
    local line op n dst i failed=0
    local -a lines=()
    [[ -e "$TXN/journal" ]] || return 0
    # A last line without an end was cut off, so its change never happened
    while IFS= read -r line; do lines+=("$line"); done < "$TXN/journal"
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        IFS=$'\t' read -r op n dst <<< "${lines[i]}"
        [[ "$dst" == /* ]] || continue
        rm -f -- "${dst:?}.${APP:?}-new"
        case "$op" in
            restore)
                if [[ ! -L "$TXN/old/$n" ]] && cmp -s -- "$TXN/old/$n" "$dst"; then continue; fi
                save_edits "$dst"
                if ! cp -a -- "$TXN/old/$n" "$dst.$APP-new" || ! mv -fT -- "$dst.$APP-new" "$dst"; then
                    err "Could not put back $dst"
                    failed=1
                fi ;;
            remove) save_edits "$dst"; rm -f -- "${dst:?}" || failed=1 ;;
            rmdir)  rmdir -- "$dst" 2>/dev/null ;;
        esac
    done
    if [[ "$failed" -ne 0 ]]; then
        err "The old files are in $TXN/old. Check for a full disk or a write-protected file, then run $APP again to retry."
        return 1
    fi
    txn_commit
    if [[ "$RELOADED" == true ]]; then
        RELOADED=false
        nginx_check && nginx_reload
    fi
    return 0
}

# The journal goes first: without it, whatever is left is only rubbish
txn_commit() {
    rm -f "${TXN:?}/journal"
    rm -rf "${TXN:?}"
}

# Runs on every exit, including errors, Ctrl+C and a closed shell
on_exit() {
    local rc=$?
    trap '' INT TERM HUP PIPE
    if [[ "$LOCKED" == true ]]; then
        if [[ -s "$TXN/journal" ]]; then
            say "Putting everything back the way it was." >&2
            txn_rollback
        else
            rm -rf "${TXN:?}"
        fi
    fi
    [[ -n "$WORK" ]] && rm -rf "${WORK:?}"
    exit "$rc"
}

# -----------------------------------------------------------------------------
# Certificates
# -----------------------------------------------------------------------------

NOW=$(date +%s)
CA_PASS=""

# Reads a certificate into C_END (seconds), C_LEFT (days), C_NAMES and C_SERVER
# (true when it is marked for use by servers)
read_cert() {
    local out end
    C_END=0 C_LEFT=0 C_NAMES="" C_SERVER=false
    out=$(openssl x509 -in "$1" -noout -enddate -ext subjectAltName,extendedKeyUsage 2>/dev/null) || return 1
    end=$(sed -n 's/^notAfter=//p' <<< "$out")
    [[ -n "$end" ]] || return 1
    C_END=$(date -d "$end" +%s 2>/dev/null) || return 1
    C_LEFT=$(( (C_END - NOW) / 86400 ))
    [[ "$C_END" -gt "$NOW" ]] || C_LEFT=-1
    C_NAMES=$(grep -oE '(DNS|IP Address):[^,[:space:]]+' <<< "$out" | sed -E 's/^(DNS|IP Address)://' | tr '\n' ' ')
    C_NAMES="${C_NAMES% }"
    [[ "$out" == *"TLS Web Server Authentication"* ]] && C_SERVER=true
    return 0
}

signed_by_ca() { openssl verify -no_check_time -CAfile "$CA_CRT" "$1" &>/dev/null; }

load_ca() {
    local a b
    command -v openssl &>/dev/null || die "openssl is not installed"
    [[ -f "$CA_CRT" ]] || die "There is no CA certificate at $CA_CRT. The README shows how to create a CA."
    [[ -f "$CA_KEY" ]] || die "There is no CA key at $CA_KEY"
    read_cert "$CA_CRT" || die "$CA_CRT is not a valid certificate"
    CA_END=$C_END CA_LEFT=$C_LEFT

    if grep -q ENCRYPTED "$CA_KEY" 2>/dev/null; then
        [[ -t 0 ]] || die "The CA key has a passphrase, so this only works when someone is there to type it"
        IFS= read -rsp "Passphrase of the CA key: " CA_PASS || exit 1
        echo
    fi
    a=$(openssl x509 -in "$CA_CRT" -noout -pubkey 2>/dev/null)
    if ! b=$(CA_PASS="$CA_PASS" openssl pkey -in "$CA_KEY" -passin env:CA_PASS -pubout 2>"$WORK/err"); then
        [[ -n "$CA_PASS" ]] && die "That passphrase does not open the CA key"
        die "Can't read the CA key $CA_KEY: $(head -1 "$WORK/err")"
    fi
    [[ "$a" == "$b" ]] || die "$CA_KEY does not belong to $CA_CRT"
    # A certificate can only point to the key id of the CA when it has one.
    # OpenSSL 3 would then use the serial number, which changes with --renew-ca.
    CA_KEYID=$(openssl x509 -in "$CA_CRT" -noout -ext subjectKeyIdentifier 2>/dev/null | grep -oE '([0-9A-F]{2}:)+[0-9A-F]{2}')
}

subject_part() { # <field> <value>; empty values are left out
    local v
    [[ -n "$2" ]] || return 0
    v=$(sed 's/[\\/+=]/\\&/g' <<< "$2")
    printf '/%s=%s' "$1" "$v"
}

# issue_cert <names, main one first> <file to create, without extension>
issue_cert() {
    local names="$1" out="$2" main subject n=0 item days usage="digitalSignature"
    local -a key=(ec -pkeyopt ec_paramgen_curve:P-256)
    main="${names%% *}"
    # A certificate is useless after its CA expires, whatever its own date says
    days=$DAYS_VALID
    [[ "$CA_LEFT" -ge "$days" ]] || days=$CA_LEFT
    if [[ "$KEY_TYPE" == rsa ]]; then
        key=(rsa:2048)
        usage+=",keyEncipherment"
    fi
    subject="$(subject_part C "${COUNTRY^^}")$(subject_part ST "$STATE")$(subject_part O "$ORG")"
    # The common name holds 64 characters. Browsers only look at the names below.
    [[ "${#main}" -gt 64 && -n "$subject" ]] || subject+="/CN=${main:0:64}"

    {
        printf '[req]\ndistinguished_name=dn\n[dn]\n[ext]\nbasicConstraints=critical,CA:FALSE\n'
        printf 'keyUsage=critical,%s\nextendedKeyUsage=serverAuth\n' "$usage"
        if [[ -n "$CA_KEYID" ]]; then printf 'authorityKeyIdentifier=keyid\n'
        elif [[ "$(openssl version)" != "OpenSSL 1."* ]]; then printf 'authorityKeyIdentifier=none\n'; fi
        printf 'subjectKeyIdentifier=hash\nsubjectAltName=@names\n[names]\n'
        for item in $names; do
            n=$((n + 1))
            if is_ipv4 "$item" || [[ "$item" == *:* ]]; then printf 'IP.%d=%s\n' "$n" "$item"; else printf 'DNS.%d=%s\n' "$n" "$item"; fi
        done
    } > "$out.cnf" || return 1

    if ! { (umask 077; openssl req -new -newkey "${key[@]}" -nodes -keyout "$out.key" -out "$out.csr" \
                -config "$out.cnf" -utf8 -subj "$subject") &&
            CA_PASS="$CA_PASS" openssl x509 -req -in "$out.csr" -CA "$CA_CRT" -CAkey "$CA_KEY" -passin env:CA_PASS \
                -set_serial "0x$(openssl rand -hex 16)" -days "$days" -sha256 \
                -extfile "$out.cnf" -extensions ext -out "$out.crt" &&
            openssl verify -purpose sslserver -CAfile "$CA_CRT" "$out.crt"; } > "$out.log" 2>&1; then
        err "Could not create a certificate for $main:"
        grep -vE '^(\.|\+|-----)' "$out.log" | tail -4 >&2
        return 1
    fi
}

# issue_all <names of site 1> <names of site 2> ...; several at a time
issue_all() {
    local n=0 failed=0 pid names
    local -a pids=()
    for names in "$@"; do
        [[ -z "$names" ]] || { issue_cert "$names" "$TXN/new/$n" 9>&- & pids+=("$!"); }
        n=$((n + 1))
        if [[ "${#pids[@]}" -ge 8 ]]; then
            for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
            pids=()
            [[ "$failed" -eq 0 ]] || return 1
        fi
    done
    for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
    return "$failed"
}

warn_ca() {
    if [[ "$CA_LEFT" -lt "$DAYS_VALID" ]]; then
        warn "Your CA expires in $CA_LEFT days, and no certificate can outlast it. Run \"$APP --renew-ca\" soon."
    fi
}

refuse_expired_ca() {
    [[ "$CA_LEFT" -ge 1 ]] || die "Your CA has expired or expires today. Run \"$APP --renew-ca\" first."
}

# -----------------------------------------------------------------------------
# Nginx
# -----------------------------------------------------------------------------

NGINX_OUT=""
NGINX_RUNNING=false

nginx_check() { NGINX_OUT=$(nginx -T 2>&1); }

show_nginx_errors() { grep -E '\[(emerg|alert|crit|error)\]|test failed' <<< "$NGINX_OUT" | head -5 | sed 's/^/  /' >&2; }

# require_nginx [name...]: a problem in the files of these sites is fine, because
# they are about to be replaced
require_nginx() {
    local name
    command -v nginx &>/dev/null || die "Nginx is not installed"
    [[ -d "$SITES_AVAILABLE" && -d "$SITES_ENABLED" ]] ||
        die "Nginx has no $SITES_AVAILABLE and $SITES_ENABLED. Set SITES_AVAILABLE and SITES_ENABLED in $CONF_FILE"
    if ! nginx_check; then
        for name in "$@"; do
            if grep -F '[emerg]' <<< "$NGINX_OUT" | grep -qF -e "$ISSUED_DIR/$name/" -e "$SITES_ENABLED/$name:"; then return 0; fi
        done
        err "Your Nginx config already has a problem, so nothing was changed:"
        show_nginx_errors
        die "Fix that first. \"nginx -t\" shows the same message."
    fi
}

# Returns 0 when reloaded, 1 when that failed, 2 when Nginx is not running
nginx_reload() {
    local out
    if command -v systemctl &>/dev/null && systemctl is-active --quiet nginx 2>/dev/null; then
        out=$(systemctl reload nginx 2>&1) && return 0
    elif out=$(nginx -s reload 2>&1); then
        return 0
    else
        return 2
    fi
    err "Nginx did not reload: $out"
    return 1
}

# Files in the active config that use this name
files_with_name() {
    awk -v want="$1" '
        /^# configuration file .*:$/ { file = substr($0, 22, length($0) - 22) }
        /^[ \t]*server_name[ \t]/ {
            line = $0; sub(/;.*/, "", line); n = split(line, w, /[ \t]+/)
            for (i = 1; i <= n; i++) if (w[i] == want && !seen[file]++) print file
        }' <<< "$NGINX_OUT"
}

is_due() { [[ "${S_STATE[$1]}" == new || "${S_STATE[$1]}" == changed ]]; }

# Nginx only warns when two sites use the same name, and then ignores one
check_conflicts() {
    local i name found=0 conflicts files
    conflicts=$(grep -oE 'conflicting server name "[^"]*"' <<< "$NGINX_OUT")
    files=$(grep '^# configuration file ' <<< "$NGINX_OUT")
    for ((i = 0; i < ${#S_STATE[@]}; i++)); do
        is_due "$i" || continue
        for name in ${S_NAMES[i]}; do
            if [[ "$conflicts" == *"\"$name\""* ]]; then
                err "$name is already used by another site: $(files_with_name "$name" | grep -vxF -- "${S_LINK[i]}" | tr '\n' ' ')"
                found=1
            fi
        done
        if [[ "$files" != *"# configuration file ${S_LINK[i]}:"* ]]; then
            err "Nginx does not read $SITES_ENABLED. Add \"include $SITES_ENABLED/*;\" to the http section of nginx.conf"
            return 1
        fi
    done
    return "$found"
}

nginx_log() {
    local log
    log=$(sed -nE 's/^[[:space:]]*error_log[[:space:]]+(\/[^;[:space:]]+).*/\1/p' <<< "$NGINX_OUT" | head -1)
    printf '%s' "${log:-$ROOT/var/log/nginx/error.log}"
}

# "Reloaded" only means that Nginx got the message. It can still refuse, for
# example because another program uses port 80, and then it would not start
# again after a reboot. Its log is the only place where it says so.
nginx_took_it() { # <name of a site in this run> <size of the log before the reload>
    local want try new
    [[ "${NGINX_CERT_PROBE:-yes}" == yes ]] || return 0
    want=$(openssl x509 -in "$ISSUED_DIR/$1/$1.crt" -noout -fingerprint -sha256)
    for try in 1 2 3 4 5 6 7 8 9 10; do
        [[ "$(served_cert "$1")" != "$want" ]] || return 0
        new=$(tail -c "+$(($2 + 1))" "$(nginx_log)" 2>/dev/null | grep -F '[emerg]' | sort -u -k 6 | head -3)
        if [[ -n "$new" ]]; then
            err "Nginx refused the new config:"
            printf '%s\n' "  ${new//$'\n'/$'\n'  }" >&2
            [[ "$new" != *"in use"* ]] || say "Another program uses that port. \"ss -ltnp\" shows which one." >&2
            return 1
        fi
        [[ "$try" -eq 10 ]] || sleep 0.2
    done
    return 0
}

# Tests the new config, then reloads. A failure here undoes the whole run.
apply_nginx() { # <name of a site in this run>
    local size
    if ! nginx_check; then
        err "Nginx does not accept the result:"
        show_nginx_errors
        return 1
    fi
    check_conflicts || return 1
    size=$(stat -L -c %s "$(nginx_log)" 2>/dev/null) || size=0
    RELOADED=true
    nginx_reload
    case $? in
        0) NGINX_RUNNING=true
           nginx_took_it "$1" "$size" || return 1 ;;
        1) return 1 ;;
        *) warn "Nginx is not running. Start it with: systemctl start nginx" ;;
    esac
    return 0
}

write_config() { # <names> <target> <certificate path without extension>
    local listen="443 ssl http2" http2="" v
    # Nginx 1.25.1 moved http2 to a setting of its own
    v=$(nginx -v 2>&1)
    if [[ "$v" =~ /([0-9]+)\.([0-9]+)\.([0-9]+) ]] &&
        (( BASH_REMATCH[1] * 1000000 + BASH_REMATCH[2] * 1000 + BASH_REMATCH[3] >= 1025001 )); then
        listen="443 ssl" http2=$'\n    http2 on;'
    fi
    cat <<CONFIG
# Created by $APP. You can edit this file: renewing a certificate never changes
# it, and setting up the site again saves a copy first.

server {
    listen 80;
    server_name $1;
    return 301 https://\$host\$request_uri;
}

server {
    listen $listen;$http2
    server_name $1;

    ssl_certificate     $3.crt;
    ssl_certificate_key $3.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:nginx_cert:10m;
    ssl_session_timeout 10m;
CONFIG
    if [[ "$HSTS" == yes ]]; then
        printf '\n    add_header Strict-Transport-Security "max-age=31536000" always;\n'
    fi
    cat <<CONFIG

    # Upload limit (0 = none). Uploads go straight to the service instead of
    # filling this server's disk first.
    client_max_body_size $MAX_UPLOAD;

    location / {
        proxy_pass $2;
        proxy_http_version 1.1;
        proxy_request_buffering off;

        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # WebSockets, for consoles and live pages that may sit idle
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
}
CONFIG
}

# -----------------------------------------------------------------------------
# Setting up sites
# -----------------------------------------------------------------------------

same_names() {
    [[ "$(tr ' ' '\n' <<< "$1" | sort -u)" == "$(tr ' ' '\n' <<< "$2" | sort -u)" ]]
}

# Compares each site with what is there: new, same or changed
compare_sites() {
    local i name crt conf link old why
    local -A links=()
    # A site can be turned on under another name, such as 10-app.lan
    while IFS= read -r link; do links["$(readlink -f -- "$link")"]="$link"; done < <(find "$SITES_ENABLED" -maxdepth 1 -type l 2>/dev/null)
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        name="${S_NAME[i]}" why=""
        crt="$ISSUED_DIR/$name/$name.crt" conf="$SITES_AVAILABLE/$name" link="$SITES_ENABLED/$name"
        if [[ ! -e "$link" && -e "$conf" ]]; then link="${links["$(readlink -f -- "$conf")"]:-$link}"; fi
        S_LINK[i]="$link" S_WHY[i]=""
        if [[ ! -e "$crt" && ! -e "$conf" && ! -e "$link" && ! -L "$link" ]]; then
            S_STATE[i]=new
            continue
        fi
        if [[ -e "$link" && "$(readlink -f -- "$link")" != "$(readlink -f -- "$conf")" ]]; then
            die "$link is not a link to $conf, so it was not made by $APP. Move it away first. Nothing was changed."
        fi
        if [[ ! -e "$conf" ]]; then
            why="there is a certificate but no Nginx config"
        elif [[ ! -e "$crt" ]] && grep -qF -- "$crt" "$conf"; then
            why="its certificate is missing"
        elif [[ ! -e "$crt" ]]; then
            why="there is an Nginx config that $APP did not make"
        elif ! read_cert "$crt" || [[ ! -s "${crt%.crt}.key" ]]; then
            why="its certificate is damaged"
        else
            old=$(sed -nE 's/^[[:space:]]*proxy_pass[[:space:]]+([^;[:space:]]+)[[:space:]]*;.*/\1/p' "$conf" | head -1)
            old="${old%/}"
            [[ "$old" == "${S_TARGET[i]}" ]] || why="target ${old:-none} becomes ${S_TARGET[i]}"
            if ! same_names "$C_NAMES" "${S_NAMES[i]}"; then
                why+="${why:+, }names \"$C_NAMES\" become \"${S_NAMES[i]}\""
            fi
            [[ -n "$why" || -e "$link" ]] || why="it is turned off"
        fi
        if [[ -n "$why" ]]; then
            S_STATE[i]=changed S_WHY[i]="$why"
        else
            S_STATE[i]=same
            if [[ "$C_SERVER" != true || "$C_LEFT" -le "$RENEW_DAYS" ]] || ! signed_by_ca "$crt"; then S_WHY[i]="needs renewing"; fi
        fi
    done
}

place_site() { # <index>
    local name="${S_NAME[$1]}" conf link dir key crt real new="$TXN/new/$1" copy
    conf="$SITES_AVAILABLE/$name" link="${S_LINK[$1]}" dir="$ISSUED_DIR/$name"
    write_config "${S_NAMES[$1]}" "${S_TARGET[$1]}" "$dir/$name" > "$new.conf" || return 1

    if [[ -e "$conf" ]] && ! cmp -s "$new.conf" "$conf"; then
        copy="$BACKUP_DIR/$name.$(date +%Y%m%d-%H%M%S)"
        if ! (umask 077; mkdir -p "$BACKUP_DIR") || ! cp -L -- "$conf" "$copy"; then return 1; fi
        say "The old Nginx config of $name is saved as $copy"
    fi
    key=$(real_file "$dir/$name.key"); crt=$(real_file "$dir/$name.crt"); real=$(real_file "$conf")
    txn_mkdir "$dir" && txn_save "$key" "$crt" "$real" "$link" &&
        txn_put "$new.key" "$key" 600 &&
        txn_put "$new.crt" "$crt" 644 &&
        txn_put "$new.conf" "$real" 644 || return 1
    [[ -e "$link" ]] || ln -sfn -- "$conf" "$link"
}

# What the user would otherwise find out in the browser. Only ever warns.
check_site() { # <index>
    local name="${S_NAME[$1]}" host ips own
    clean_target "${S_TARGET[$1]}"
    host="${T_HOST#[}"; host="${host%]}"
    # shellcheck disable=SC2016 # expands in the inner shell
    if ! timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$host" "$T_PORT" 2>/dev/null; then
        warn "$name: nothing answers at $host port $T_PORT. Is the service running?"
    elif [[ "$T_SCHEME" == http ]] &&
        timeout 3 openssl s_client -connect "$T_HOST:$T_PORT" </dev/null 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; then
        warn "$name: $T_HOST:$T_PORT only speaks HTTPS. Use https://$T_HOST:$T_PORT as the target."
    fi
    ips=$(timeout 3 getent ahostsv4 "$name" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')
    own=$(hostname -I 2>/dev/null)
    if [[ -z "$ips" ]]; then
        warn "$name is not in your DNS yet. Point it at this server${own:+ (${own%% *})}, not at the service."
    elif [[ -n "$own" ]] && ! tr ' ' '\n' <<< "$ips" | grep -qxF -f <(tr ' ' '\n' <<< "127.0.0.1 127.0.1.1 $own" | grep .); then
        warn "$name points to ${ips% } in your DNS, but this server is ${own%% *}"
    fi
}

served_cert() { # [name]; the certificate Nginx really hands out
    local -a sni=(-noservername)
    [[ $# -eq 0 ]] || sni=(-servername "$1")
    timeout 3 openssl s_client -connect 127.0.0.1:443 "${sni[@]}" </dev/null 2>/dev/null |
        openssl x509 -noout -fingerprint -sha256 2>/dev/null
}

check_served() {
    local i name ip want try ok
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        is_due "$i" || continue
        name="${S_NAME[i]}" ok=false
        want=$(openssl x509 -in "$ISSUED_DIR/$name/$name.crt" -noout -fingerprint -sha256)
        # Nginx takes a moment to switch over
        for try in 1 2 3 4 5 6; do
            if [[ "$(served_cert "$name")" == "$want" ]]; then ok=true; break; fi
            [[ "$try" -eq 6 ]] || sleep 0.3
        done
        if [[ "$ok" != true ]]; then
            warn "$name: Nginx reloaded but is not using the new certificate. Check \"systemctl status nginx\"."
            continue
        fi
        for ip in ${S_NAMES[i]}; do
            is_ipv4 "$ip" || continue
            # Browsers don't send a name when they open an IP address
            [[ "$(served_cert)" == "$want" ]] ||
                warn "https://$ip shows another site's certificate. To change that, add \"default_server\" to the \"listen 443\" line in $SITES_AVAILABLE/$name"
        done
    done
}

setup_sites() {
    local i new=0 same=0 changed=0 kept=0 old_style=false item first="" before answer word
    local -a todo=() replaced=()
    load_ca
    refuse_expired_ca
    [[ "$DRY_RUN" == true ]] || take_lock
    compare_sites
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        case "${S_STATE[i]}" in
            new)
                new=$((new + 1))
                [[ "$DRY_RUN" != true ]] || say "Would set up ${S_NAME[i]} -> ${S_TARGET[i]}" ;;
            same)
                same=$((same + 1))
                say "${S_NAME[i]} is already set up"
                [[ -z "${S_WHY[i]}" ]] || old_style=true ;;
            changed)
                changed=$((changed + 1))
                say "${S_NAME[i]} already exists: ${S_WHY[i]}" ;;
        esac
    done
    [[ "$old_style" == false ]] || say "Some of these certificates need replacing. Run: $APP --renew"
    if [[ $((new + changed)) -eq 0 ]]; then
        say "Nothing to do."
        return 0
    fi
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        [[ "${S_STATE[i]}" != changed ]] || replaced+=("${S_NAME[i]}")
    done
    require_nginx "${replaced[@]}"
    if [[ "$DRY_RUN" == true ]]; then
        say "Dry run: $new new, $changed to replace, $same already set up. Nothing was changed."
        return 0
    fi

    if [[ "$changed" -gt 0 ]]; then
        before="${S_STATE[*]} ${S_WHY[*]}"
        ask_unlocked "Replace what is there for $changed of them?"
        answer=$?
        compare_sites
        [[ "$before" == "${S_STATE[*]} ${S_WHY[*]}" ]] || die "Something changed while waiting for your answer. Run this again."
        case $answer in
            1) kept=$changed ;;
            2) kept=$changed; say "To replace what is there, run this again with --yes." >&2 ;;
        esac
        if [[ "$kept" -gt 0 ]]; then
            changed=0
            for ((i = 0; i < ${#S_NAME[@]}; i++)); do
                [[ "${S_STATE[i]}" != changed ]] || S_STATE[i]=kept
            done
            if [[ "$new" -eq 0 ]]; then say "Nothing was changed."; return 1; fi
            # Without the replacements, a broken one is a problem again
            require_nginx
        fi
    fi

    txn_begin
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        if is_due "$i"; then todo+=("${S_NAMES[i]}"); else todo+=(""); fi
    done
    for item in "${todo[@]}"; do [[ -z "$item" ]] || { first="${item%% *}"; break; }; done
    issue_all "${todo[@]}" || die "Nothing was changed."
    txn_mkdir "$ISSUED_DIR" || die "Can't create $ISSUED_DIR"
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        is_due "$i" || continue
        place_site "$i" || die "Could not write the files of ${S_NAME[i]}. Is the disk full, or the file write-protected?"
    done
    apply_nginx "$first" || exit 1
    txn_commit

    word="Ready"
    [[ "$NGINX_RUNNING" == true ]] || word="Set up"
    for ((i = 0; i < ${#S_NAME[@]}; i++)); do
        is_due "$i" && good "$word: https://${S_NAME[i]} -> ${S_TARGET[i]}"
    done
    if [[ "${NGINX_CERT_PROBE:-yes}" == yes ]]; then
        [[ "$NGINX_RUNNING" == true ]] && check_served
        for ((i = 0; i < ${#S_NAME[@]}; i++)); do
            is_due "$i" && check_site "$i" 9>&- &
        done
        wait
    fi
    warn_ca
    if [[ ${#S_NAME[@]} -gt 1 ]]; then
        say "Done: $new new, $changed replaced, $same already set up, $kept left as they were."
    fi
    [[ "$kept" -eq 0 ]]
}

# -----------------------------------------------------------------------------
# Looking after them
# -----------------------------------------------------------------------------

issued_names() {
    local d
    set +f # only ever runs in a subshell
    for d in "$ISSUED_DIR"/*/; do
        d="${d%/}"; d="${d##*/}"
        [[ -e "$ISSUED_DIR/$d/$d.crt" ]] && printf '%s\n' "$d"
    done
}

show_list() {
    local name file status extra count=0
    if [[ ! -f "$CA_CRT" ]] || ! read_cert "$CA_CRT"; then die "There is no valid CA certificate at $CA_CRT"; fi
    CA_END=$C_END CA_LEFT=$C_LEFT
    command -v nginx &>/dev/null && nginx_check
    while IFS= read -r name; do
        file="$ISSUED_DIR/$name/$name.crt"
        [[ "$count" -gt 0 ]] || printf '%-32s %-12s %-10s %s\n' "NAME" "EXPIRES" "DAYS LEFT" "STATUS"
        count=$((count + 1))
        if ! read_cert "$file"; then
            printf '%-32s %-12s %-10s %s\n' "$name" "-" "-" "Damaged"
            continue
        fi
        if [[ "$C_LEFT" -lt 0 ]]; then status="Expired"
        elif ! signed_by_ca "$file"; then status="Renew (not signed by your CA)"
        elif [[ "$C_SERVER" != true ]]; then status="Renew (Apple devices reject it)"
        elif [[ "$C_LEFT" -le "$RENEW_DAYS" ]]; then status="Renew"
        else status="OK"; fi
        if [[ -n "$NGINX_OUT" && "$NGINX_OUT" != *"$file"* ]]; then status+=", not used by Nginx"; fi
        extra=$(tr ' ' '\n' <<< "$C_NAMES" | grep -vxF -- "$name" | paste -sd, -)
        [[ "$C_LEFT" -ge 0 ]] || C_LEFT=0
        printf '%-32s %-12s %-10s %s\n' "$name" "$(date -d "@$C_END" +%F)" "$C_LEFT" "$status${extra:+  (also $extra)}"
    done < <(issued_names)
    [[ "$count" -gt 0 ]] || say "No certificates yet."
    say ""
    if [[ "$CA_LEFT" -lt 0 ]]; then
        say "CA: expired on $(date -d "@$CA_END" +%F)"
    else
        say "CA: expires $(date -d "@$CA_END" +%F), $CA_LEFT days left"
    fi
    warn_ca
}

renew() {
    local name file key crt reason ours soonest="" soonest_name="" failed=0 i
    local -a names=() due=()
    load_ca
    refuse_expired_ca
    [[ "$DRY_RUN" == true ]] || take_lock
    if [[ $# -gt 0 ]]; then
        for name in "$@"; do
            clean_name "$name" || die "$ERR"
            [[ -e "$ISSUED_DIR/$NAME/$NAME.crt" ]] ||
                die "There is no certificate for $NAME. \"$APP --list\" shows them all. Nothing was changed."
            [[ " ${names[*]} " == *" $NAME "* ]] || names+=("$NAME")
        done
    else
        mapfile -t names < <(issued_names)
    fi
    [[ ${#names[@]} -gt 0 ]] || { say "There are no certificates to renew."; return 0; }

    require_nginx
    for name in "${names[@]}"; do
        file="$ISSUED_DIR/$name/$name"
        if [[ $# -eq 0 && "$NGINX_OUT" != *"$file.crt"* ]]; then
            if read_cert "$file.crt" && [[ "$C_LEFT" -le "$RENEW_DAYS" ]]; then say "Skipping $name: Nginx does not use this certificate"; fi
            continue
        fi
        # Nginx would accept a new certificate next to a key of another type, and
        # then fail for every visitor
        if [[ "$NGINX_OUT" == *"$file.crt"* && "$NGINX_OUT" != *"$file.key"* ]]; then
            err "$name: its Nginx config uses another key than $file.key, so it was not renewed"
            failed=1
            continue
        fi
        if ! read_cert "$file.crt" || [[ -z "$C_NAMES" ]]; then
            err "$name: its certificate is damaged. Set the site up again to replace it."
            failed=1
            continue
        fi
        # After switching to a new CA, everything the old one signed is due
        ours=true
        signed_by_ca "$file.crt" || ours=false
        if [[ $# -eq 0 ]]; then
            if [[ "$ours" == true && "$C_SERVER" == true && "$C_LEFT" -gt "$RENEW_DAYS" ]]; then
                if [[ -z "$soonest" || "$C_LEFT" -lt "$soonest" ]]; then soonest=$C_LEFT soonest_name=$name; fi
                continue
            fi
            # Would be due again tomorrow, and every day after that
            if [[ "$ours" == true && "$C_SERVER" == true && "$C_LEFT" -ge 0 && $((CA_END - C_END)) -lt 172800 ]]; then
                err "$name can't be renewed, because your CA expires in $CA_LEFT days. Run \"$APP --renew-ca\"."
                failed=1
                continue
            fi
        fi
        due+=("$name")
        # The main name has to stay first
        S_NAMES+=("$name$(tr ' ' '\n' <<< "$C_NAMES" | grep -vxF -- "$name" | sed 's/^/ /' | tr -d '\n')")
        reason="expires in $C_LEFT days"
        [[ "$C_LEFT" -ge 0 ]] || reason="expired"
        [[ "$C_SERVER" == true ]] || reason="rejected by Apple devices"
        [[ "$ours" == true ]] || reason="not signed by your current CA"
        [[ "$DRY_RUN" != true ]] || say "Would renew $name ($reason)"
    done

    if [[ ${#due[@]} -eq 0 ]]; then
        if [[ -n "$soonest" ]]; then say "Nothing to renew. The first to expire is $soonest_name, in $soonest days."
        elif [[ "$failed" -eq 0 ]]; then say "Nothing to renew."; fi
        warn_ca
        return "$failed"
    fi
    if [[ "$DRY_RUN" == true ]]; then say "Dry run: nothing was changed."; return "$failed"; fi

    txn_begin
    issue_all "${S_NAMES[@]}" || die "Nothing was changed."
    for ((i = 0; i < ${#due[@]}; i++)); do
        file="$ISSUED_DIR/${due[i]}/${due[i]}"
        key=$(real_file "$file.key"); crt=$(real_file "$file.crt")
        if ! txn_save "$key" "$crt" || ! txn_put "$TXN/new/$i.key" "$key" 600 || ! txn_put "$TXN/new/$i.crt" "$crt" 644; then
            die "Could not write the files of ${due[i]}. Is the disk full, or the file write-protected?"
        fi
    done
    apply_nginx "${due[0]}" || exit 1
    txn_commit
    for name in "${due[@]}"; do
        read_cert "$ISSUED_DIR/$name/$name.crt"
        good "Renewed $name until $(date -d "@$C_END" +%F)"
    done
    warn_ca
    return "$failed"
}

renew_ca() {
    local new name backup text bits dst bad=0
    load_ca
    take_lock
    text=$(openssl x509 -in "$CA_CRT" -noout -text)
    bits=$(sed -nE 's/.*Public-Key: \(([0-9]+) bit\).*/\1/p' <<< "$text")
    if [[ "$text" == *rsaEncryption* && "${bits:-0}" -lt 2048 ]]; then
        die "Your CA key has only $bits bits, which browsers and phones reject. You need a new CA, as the README explains."
    fi
    if [[ "$CA_LEFT" -lt 0 ]]; then
        say "Your CA expired on $(date -d "@$CA_END" +%F)."
    else
        say "Your CA expires on $(date -d "@$CA_END" +%F), in $CA_LEFT days."
    fi
    [[ "$CA_LEFT" -lt "$DAYS_VALID" ]] || say "It is not urgent: it still outlasts any new certificate."
    say "The new CA certificate keeps the same key, so your sites keep working."
    say "Every device that trusts the CA needs the new certificate installed before the old one expires."
    text=$(sha256sum < "$CA_CRT")
    ask_unlocked "Renew the CA for $CA_DAYS days?"
    case $? in
        1) say "Nothing was changed."; return 1 ;;
        2) die "Add --yes to confirm" ;;
    esac
    [[ "$text" == "$(sha256sum < "$CA_CRT")" ]] || die "The CA changed while waiting for your answer. Run this again."

    txn_begin
    new="$TXN/new/ca.crt"
    # A new serial number: Firefox refuses two certificates that share one
    if ! CA_PASS="$CA_PASS" openssl x509 -in "$CA_CRT" -signkey "$CA_KEY" -passin env:CA_PASS -days "$CA_DAYS" -sha256 \
        -set_serial "0x$(openssl rand -hex 16)" -out "$new" 2>"$WORK/err"; then
        err "$(head -3 "$WORK/err")"
        die "Could not renew the CA. Nothing was changed."
    fi
    # Some CAs carry the serial number of their old self, which can't be right anymore
    if ! openssl verify -CAfile "$new" "$new" &>/dev/null; then
        printf '[ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=%s\n' \
            "${CA_KEYID:-hash}" > "$WORK/ca.cnf"
        CA_PASS="$CA_PASS" openssl x509 -in "$CA_CRT" -clrext -signkey "$CA_KEY" -passin env:CA_PASS -days "$CA_DAYS" \
            -sha256 -set_serial "0x$(openssl rand -hex 16)" -extfile "$WORK/ca.cnf" -extensions ca -out "$new" 2>/dev/null
        openssl verify -CAfile "$new" "$new" &>/dev/null || die "The renewed CA certificate is not valid. Nothing was changed."
    fi
    if ! read_cert "$new" || [[ "$C_END" -le "$CA_END" ]]; then
        die "The new CA would not last longer than the old one. Raise CA_DAYS in $CONF_FILE"
    fi
    while IFS= read -r name; do
        if openssl verify -no_check_time -CAfile "$CA_CRT" "$ISSUED_DIR/$name/$name.crt" &>/dev/null &&
            ! openssl verify -no_check_time -CAfile "$new" "$ISSUED_DIR/$name/$name.crt" &>/dev/null; then
            err "$name would stop working with the new CA. Replace its certificate first: $APP --renew $name"
            bad=1
        fi
    done < <(issued_names)
    [[ "$bad" -eq 0 ]] || die "Nothing was changed."

    backup="$CA_DIR/rootCA-until-$(date -d "@$CA_END" +%F).crt"
    [[ ! -e "$backup" ]] || backup="${backup%.crt}-$NOW.crt"
    if ! cp -L -- "$CA_CRT" "$backup" || ! dst=$(real_file "$CA_CRT") || ! txn_save "$dst" || ! txn_put "$new" "$dst" 644; then die "Could not write to $CA_DIR"; fi
    txn_commit
    good "The CA is now valid until $(date -d "@$C_END" +%F)."
    say ""
    say "Next, install $CA_CRT on every device that trusts your CA."
    if [[ "$CA_LEFT" -ge 1 ]]; then
        say "You have until $(date -d "@$CA_END" +%F). Until then the old one works too."
    else
        say "The old one has expired, so sites show a warning on each device until you do."
    fi
    say "Then run \"$APP --renew\" to replace certificates that are about to expire."
    say "The old CA certificate is saved as $backup"
}

# -----------------------------------------------------------------------------
# Schedule (a systemd timer)
# -----------------------------------------------------------------------------

schedule() {
    local next last result
    command -v systemctl &>/dev/null || die "Can't find systemctl - scheduling needs systemd."
    case "$1" in
        on)
            [[ -x "$INSTALL_PATH" ]] || die "Install the script as $INSTALL_PATH first (see the README)."
            [[ -f "$CA_KEY" ]] || die "There is no CA key at $CA_KEY"
            ! grep -q ENCRYPTED "$CA_KEY" ||
                die "The CA key has a passphrase, so nothing can be renewed without you. Run \"$APP --renew\" yourself."
            cat > "$UNIT_DIR/$APP.service" <<UNIT || die "Can't write to $UNIT_DIR"
[Unit]
Description=Renew certificates that are about to expire
After=nginx.service

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH --renew
UNIT
            cat > "$UNIT_DIR/$APP.timer" <<UNIT || die "Can't write to $UNIT_DIR"
[Unit]
Description=Check every day for certificates to renew

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
            if ! systemctl daemon-reload || ! systemctl enable --quiet "$APP.timer" || ! systemctl restart "$APP.timer"; then
                die "Could not turn on $APP.timer"
            fi
            schedule status
            ;;
        off)
            if [[ ! -e "$UNIT_DIR/$APP.timer" ]]; then say "It was not scheduled."; return 0; fi
            systemctl disable --now --quiet "$APP.timer" || die "Could not turn off $APP.timer"
            rm -f "${UNIT_DIR:?}/${APP:?}.timer" "${UNIT_DIR:?}/${APP:?}.service"
            systemctl daemon-reload
            say "Schedule turned off. Certificates are no longer renewed by themselves."
            ;;
        status)
            if ! systemctl is-active --quiet "$APP.timer"; then say "Schedule: off"; return 0; fi
            next=$(systemctl show "$APP.timer" -p NextElapseUSecRealtime --value)
            last=$(systemctl show "$APP.service" -p ExecMainExitTimestamp --value)
            result=$(systemctl show "$APP.service" -p Result --value)
            say "Schedule: on, checks every day"
            say "Next check: ${next:-unknown}"
            if [[ -z "$last" || "$last" == "n/a" ]]; then say "Last check: none since the server started"
            elif [[ "$result" == success ]]; then say "Last check: $last, no problems"
            else say "Last check: $last, failed (see: journalctl -u $APP)"; fi
            ;;
    esac
}

# -----------------------------------------------------------------------------
# Start
# -----------------------------------------------------------------------------

ACTION="" LIST_FILE="" SANS="" DRY_RUN=false YES=false SCHEDULE="on"
ARG_NAME="" ARG_TARGET="" WORDS=()

set_action() {
    [[ -z "$ACTION" || "$ACTION" == "$1" ]] || usage_error "--$ACTION and --$1 can't be combined"
    ACTION="$1"
}
need_value() { [[ -n "${2:-}" && ( "$2" == - || "$2" != -* ) ]] || usage_error "$1 needs a value"; }

while [[ $# -gt 0 ]]; do
    # --san=a,b means the same as --san a,b
    if [[ "$1" == --*=* ]]; then set -- "${1%%=*}" "${1#*=}" "${@:2}"; fi
    case "$1" in
        -d|--domain)  need_value "$@"; ARG_NAME="$2"; shift ;;
        -p|--proxy)   need_value "$@"; ARG_TARGET="$2"; shift ;;
        --san|--sans) need_value "$@"; SANS+=",$2"; shift ;;
        -f|--file)    need_value "$@"; set_action file; LIST_FILE="$2"; shift ;;
        -l|--list)    set_action list ;;
        --renew)      set_action renew ;;
        --renew-ca)   set_action renew-ca ;;
        --schedule)
            set_action schedule
            case "${2:-}" in
                on|off|status) SCHEDULE="$2"; shift ;;
                ""|-*) ;;
                *) usage_error "--schedule takes on, off or status, not \"$2\"" ;;
            esac ;;
        -n|--dry-run) DRY_RUN=true ;;
        -y|--yes)     YES=true ;;
        -V|--version) say "$APP $VERSION"; exit 0 ;;
        -h|--help)    usage; exit 0 ;;
        -*)           usage_error "Unknown option: $1" ;;
        *)            WORDS+=("$1") ;;
    esac
    shift
done

if [[ -n "$ACTION" && -n "$ARG_NAME$ARG_TARGET$SANS" ]]; then usage_error "--$ACTION can't be combined with a site"; fi
if [[ "$ACTION" =~ ^(file|list|renew-ca|schedule)$ && ${#WORDS[@]} -gt 0 ]]; then usage_error "Unexpected: ${WORDS[*]}"; fi
if [[ "$ACTION" =~ ^(list|renew-ca|schedule)$ && "$DRY_RUN" == true ]]; then usage_error "--dry-run only works when setting up or renewing sites"; fi

if [[ -z "$ACTION" ]]; then
    if [[ -z "$ARG_NAME" && ${#WORDS[@]} -gt 0 ]]; then ARG_NAME="${WORDS[0]}"; WORDS=("${WORDS[@]:1}"); fi
    if [[ -z "$ARG_TARGET" && ${#WORDS[@]} -gt 0 ]]; then ARG_TARGET="${WORDS[0]}"; WORDS=("${WORDS[@]:1}"); fi
    [[ ${#WORDS[@]} -eq 0 ]] || usage_error "Unexpected: ${WORDS[*]}. Extra names go after --san"
    if [[ -z "$ARG_NAME" ]]; then
        [[ -z "$ARG_TARGET$SANS" ]] || usage_error "The name of the site is missing"
        [[ -t 0 ]] || usage_error "The name and target of the site are missing"
    fi
fi

if [[ $EUID -ne 0 && -z "$ROOT" ]]; then die "Run this as root, for example with sudo."; fi
load_settings
WORK=$(mktemp -d) || die "Can't create a temporary folder. Is the disk full, or the file write-protected?"
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 141' PIPE

case "$ACTION" in
    "")
        if [[ -n "$ARG_NAME" ]]; then
            add_site "$ARG_NAME" "$ARG_TARGET" "$SANS" || die "$ERR"
        else
            ask_for_site
        fi
        setup_sites ;;
    file)     read_list "$LIST_FILE"; setup_sites ;;
    list)     show_list ;;
    renew)    renew "${WORDS[@]}" ;;
    renew-ca) renew_ca ;;
    schedule) schedule "$SCHEDULE" ;;
esac
