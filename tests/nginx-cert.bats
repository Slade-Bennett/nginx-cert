#!/usr/bin/env bats
# Runs the real script and the real openssl in a temporary folder. Nginx and
# systemd are the fakes in tests/mocks, so nothing on this machine is touched.

SCRIPT="$BATS_TEST_DIRNAME/../nginx-cert.sh"

setup_file() {
    # One CA for all tests, because making a key takes a moment
    export SHARED="$BATS_FILE_TMPDIR"
    make_ca "$SHARED" 3650
}

make_ca() { # <folder> <days>
    openssl req -x509 -new -nodes -newkey rsa:2048 -sha256 -days "$2" -subj "/CN=Test CA" \
        -keyout "$1/ca.key" -out "$1/ca.crt" 2>/dev/null
}

setup() {
    export NGINX_CERT_ROOT="$BATS_TEST_TMPDIR/root" NGINX_CERT_PROBE=no
    export PATH="$BATS_TEST_DIRNAME/mocks:$PATH"
    unset MOCK_NGINX_VERSION MOCK_NGINX_NO_INCLUDE MOCK_NGINX_STOPPED MOCK_SYSTEMCTL_FAIL
    R="$NGINX_CERT_ROOT"
    CA="$R/etc/local-ca"
    SITES="$R/etc/nginx/sites-available"
    ENABLED="$R/etc/nginx/sites-enabled"
    mkdir -p "$CA/private" "$SITES" "$ENABLED" "$R/etc/systemd/system" "$R/usr/local/bin"
    cp "$SHARED/ca.crt" "$CA/rootCA.crt"
    cp "$SHARED/ca.key" "$CA/private/rootCA.key"
    : > "$R/calls"
}

cert() { echo "$CA/issued/$1/$1.crt"; }
serial() { openssl x509 -in "$(cert "$1")" -noout -serial; }
state() { (cd "$R" && find etc -type f -exec sha256sum {} + | sort; find etc -type l | sort); }

# Bats ignores a failing "! command" that isn't the last line of a test
refute() {
    if "$@"; then echo "should have failed: $*"; return 1; fi
}

# Fails when the last run left anything half done
nothing_pending() {
    [ ! -e "$R/var/lib/nginx-cert/pending" ]
    [ -z "$(find "$R" -name '*nginx-cert-new')" ]
}

# Makes a certificate like version 2 did: for any number of days, without the
# mark for servers
old_cert() { # <name> <days> [ca folder]
    local d="$CA/issued/$1" ca="${3:-$SHARED}"
    mkdir -p "$d"
    openssl req -new -nodes -newkey rsa:2048 -keyout "$d/$1.key" -subj "/CN=$1" 2>/dev/null |
        openssl x509 -req -CA "$ca/ca.crt" -CAkey "$ca/ca.key" -set_serial 7 -days "$2" -out "$d/$1.crt" \
            -extfile <(printf 'subjectAltName=DNS:%s,DNS:also.%s\n%s' "$1" "$1" "${EXTRA:-}") 2>/dev/null
}

# --- setting up a site ---------------------------------------------------------

@test "sets up a site that passes every check" {
    run "$SCRIPT" app.lan 10.0.0.5:3001
    [ "$status" -eq 0 ]
    [[ "$output" == *"Ready: https://app.lan -> http://10.0.0.5:3001"* ]]
    openssl verify -purpose sslserver -CAfile "$CA/rootCA.crt" "$(cert app.lan)"
    openssl x509 -in "$(cert app.lan)" -noout -ext extendedKeyUsage | grep -q "Server Authentication"
    [ "$(stat -c %a "$CA/issued/app.lan/app.lan.key")" = 600 ]
    grep -q "proxy_pass http://10.0.0.5:3001;" "$ENABLED/app.lan"
    grep -q "client_max_body_size 0;" "$ENABLED/app.lan"
    grep -q "systemctl reload nginx" "$R/calls"
    nothing_pending
}

@test "the key belongs to the certificate, for both key types" {
    for type in ec rsa; do
        echo "KEY_TYPE=$type" > "$R/etc/nginx-cert.conf"
        "$SCRIPT" "$type.lan" 10.0.0.5
        [ "$(openssl x509 -in "$(cert $type.lan)" -noout -pubkey)" = \
          "$(openssl pkey -in "$CA/issued/$type.lan/$type.lan.key" -pubout)" ]
    done
}

@test "extra names go into the certificate and the config" {
    run "$SCRIPT" app.lan 10.0.0.5:80 --san "www.lan, WWW.lan." --san=10.0.0.2
    [ "$status" -eq 0 ]
    names=$(openssl x509 -in "$(cert app.lan)" -noout -ext subjectAltName)
    [[ "$names" == *"DNS:app.lan, DNS:www.lan, IP Address:10.0.0.2"* ]]
    [ "$(grep -c "server_name app.lan www.lan 10.0.0.2;" "$SITES/app.lan")" -eq 2 ]
}

@test "the ways of typing it from version 2 still work" {
    run "$SCRIPT" -d app.lan -p http://10.0.0.5:3001
    [ "$status" -eq 0 ]
    grep -q "proxy_pass http://10.0.0.5:3001;" "$SITES/app.lan"
}

@test "names and targets are tidied up" {
    run "$SCRIPT" APP.Lan. HTTPS://10.0.0.5:08006/
    [ "$status" -eq 0 ]
    grep -q "proxy_pass https://10.0.0.5:8006;" "$SITES/app.lan"
}

@test "uses the http2 setting that fits the Nginx version" {
    "$SCRIPT" new.lan 10.0.0.5
    grep -q "http2 on;" "$SITES/new.lan"
    MOCK_NGINX_VERSION=1.22.1 "$SCRIPT" old.lan 10.0.0.5
    grep -q "listen 443 ssl http2;" "$SITES/old.lan"
    refute grep -q "http2 on;" "$SITES/old.lan"
}

@test "setting up the same site again changes nothing" {
    "$SCRIPT" app.lan 10.0.0.5:80 --san a.lan,b.lan
    before=$(state)
    run "$SCRIPT" app.lan 10.0.0.5:80 --san b.lan,a.lan
    [ "$status" -eq 0 ]
    [[ "$output" == *"already set up"* ]]
    [ "$(state)" = "$before" ]
}

@test "an existing site is only replaced with --yes, and its config is saved" {
    "$SCRIPT" app.lan 10.0.0.5:80
    echo "# my change" >> "$SITES/app.lan"
    before=$(state)
    run "$SCRIPT" app.lan 10.0.0.6:80 < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"target http://10.0.0.5:80 becomes http://10.0.0.6:80"* ]]
    [ "$(state)" = "$before" ]

    run "$SCRIPT" app.lan 10.0.0.6:80 --yes
    [ "$status" -eq 0 ]
    grep -q "10.0.0.6" "$SITES/app.lan"
    grep -q "# my change" "$R"/var/backups/nginx-cert/app.lan.*
}

@test "mistakes are explained and change nothing" {
    before=$(state)
    while IFS='|' read -r args message; do
        # shellcheck disable=SC2086
        run "$SCRIPT" $args
        echo "$args: $output"
        [ "$status" -ne 0 ]
        [[ "$output" == *"$message"* ]]
    done <<'LIST'
https://app.lan/ 10.0.0.5|Use only the name: app.lan
app.lan:443 10.0.0.5|Leave out the port
../../etc/x 10.0.0.5|not a name
app_1.lan 10.0.0.5|not a valid name
-x.lan 10.0.0.5|Unknown option
10.0.0.9 10.0.0.5|can only be extra names
app.lan|has no target
app.lan 10.0.0.5:abc|not valid
app.lan 10.0.0.5:99999|invalid port
app.lan 10.0.0.500|invalid IP
app.lan 10.0.0.5/admin|has a path
app.lan ftp://10.0.0.5|must start with
app.lan app.lan:80|points to itself
app.lan 10.0.0.5;evil|not valid
app.lan 10.0.0.5 --san 10.0.0.999|not a valid IP
app.lan 10.0.0.5 --san *.lan|wildcard
app.lan 10.0.0.5 www.lan|go after --san
app.lan 10.0.0.5 --san|needs a value
--renew --list|can't be combined
--file x --san y|can't be combined
--list --dry-run|--dry-run only works
LIST
    [ "$(state)" = "$before" ]
}

@test "bad options exit with code 2, --help and --version need nothing" {
    run "$SCRIPT" --bogus
    [ "$status" -eq 2 ]
    rm -r "$CA"
    run "$SCRIPT" --help
    [ "$status" -eq 0 ]
    run "$SCRIPT" --version
    [[ "$output" =~ ^nginx-cert\ [0-9]+\.[0-9]+ ]]
}

# --- nothing is left half done ---------------------------------------------------

@test "a config that Nginx rejects is undone completely" {
    "$SCRIPT" good.lan 10.0.0.5
    before=$(state)
    # An unrelated site breaks between the first check and the last one
    cat > "$BATS_TEST_TMPDIR/nginx" <<MOCK
#!/bin/bash
[[ "\$1" == -T && -e "$ENABLED/bad.lan" ]] && { echo "nginx: [emerg] host not found in upstream" >&2; exit 1; }
exec "$BATS_TEST_DIRNAME/mocks/nginx" "\$@"
MOCK
    chmod +x "$BATS_TEST_TMPDIR/nginx"
    PATH="$BATS_TEST_TMPDIR:$PATH" run "$SCRIPT" bad.lan nohost.invalid
    [ "$status" -eq 1 ]
    [[ "$output" == *"host not found"* ]]
    [[ "$output" != *"Ready"* ]]
    [ "$(state)" = "$before" ]
    [ ! -e "$CA/issued/bad.lan" ]
    nothing_pending
}

@test "a failed reload puts the old certificate and config back" {
    "$SCRIPT" app.lan 10.0.0.5
    before=$(state)
    MOCK_SYSTEMCTL_FAIL="reload nginx" run "$SCRIPT" app.lan 10.0.0.6 --yes
    [ "$status" -eq 1 ]
    [ "$(state)" = "$before" ]
    nothing_pending
}

@test "a run that was cut off is undone by the next one" {
    "$SCRIPT" app.lan 10.0.0.5
    before=$(state)
    pending="$R/var/lib/nginx-cert/pending"
    mkdir -p "$pending/old"
    cp -a "$CA/issued/app.lan/app.lan.key" "$pending/old/1"
    printf 'restore\t1\t%s\nremove\t-\t%s\n' "$CA/issued/app.lan/app.lan.key" "$SITES/half.lan" > "$pending/journal"
    echo junk > "$CA/issued/app.lan/app.lan.key"
    echo junk > "$SITES/half.lan"

    run "$SCRIPT" app.lan 10.0.0.5
    [ "$status" -eq 0 ]
    [[ "$output" == *"earlier run was cut off"* ]]
    [ "$(state)" = "$before" ]
    nothing_pending
}

@test "stops before changing anything when Nginx is already broken" {
    echo BROKEN > "$ENABLED/other"
    before=$(state)
    run "$SCRIPT" app.lan 10.0.0.5
    [ "$status" -eq 1 ]
    [[ "$output" == *"already has a problem"* ]]
    [ "$(state)" = "$before" ]
}

@test "a name that another site uses is refused" {
    "$SCRIPT" app.lan 10.0.0.5
    before=$(state)
    run "$SCRIPT" two.lan 10.0.0.6 --san app.lan
    [ "$status" -eq 1 ]
    [[ "$output" == *"app.lan is already used by another site: $ENABLED/app.lan"* ]]
    [ "$(state)" = "$before" ]
}

@test "notices when Nginx doesn't read sites-enabled" {
    MOCK_NGINX_NO_INCLUDE=1 run "$SCRIPT" app.lan 10.0.0.5
    [ "$status" -eq 1 ]
    [[ "$output" == *"include $ENABLED/*;"* ]]
    [ ! -e "$SITES/app.lan" ]
}

@test "a stopped Nginx is a warning, not a failure" {
    MOCK_NGINX_STOPPED=1 run "$SCRIPT" app.lan 10.0.0.5
    [ "$status" -eq 0 ]
    [[ "$output" == *"Nginx is not running"* ]]
}

@test "two runs can't get in each other's way" {
    mkdir -p "$R/run/lock"
    for i in 1 2 3 4; do "$SCRIPT" "app$i.lan" 10.0.0.5 3>&- & done
    wait
    [ "$(ls "$ENABLED" | wc -l)" -eq 4 ]
    nothing_pending
}

# --- lists -------------------------------------------------------------------------

@test "sets up a list with one reload, and skips what exists the next time" {
    printf '\xef\xbb\xbf# my sites\r\na.lan  10.0.0.1:80\r\n\r\nb.lan\t10.0.0.2:80  b2.lan,b3.lan  b4.lan # note\r\nc.lan 10.0.0.3' > "$R/list"
    run "$SCRIPT" --file "$R/list"
    [ "$status" -eq 0 ]
    [[ "$output" == *"3 new, 0 replaced, 0 already set up"* ]]
    [ "$(grep -c "reload nginx" "$R/calls")" -eq 1 ]
    grep -q "server_name b.lan b2.lan b3.lan b4.lan;" "$SITES/b.lan"

    before=$(state)
    printf '\nd.lan 10.0.0.4\n' >> "$R/list"
    run "$SCRIPT" --file "$R/list"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 new, 0 replaced, 3 already set up"* ]]
    [ "$(state | grep -v "d\.lan")" = "$before" ]
}

@test "one bad line stops the whole list, and every bad line is named" {
    printf 'a.lan 10.0.0.1\nb.lan\nc.lan 10.0.0.3:0\nd.lan 10.0.0.4 a.lan\n' > "$R/list.yml"
    run "$SCRIPT" --file "$R/list.yml"
    [ "$status" -eq 1 ]
    [[ "$output" == *"line 2: b.lan has no target"* ]]
    [[ "$output" == *"line 3:"*"invalid port"* ]]
    [[ "$output" == *"line 4: \"a.lan\" is used more than once"* ]]
    [[ "$output" == *"The list is plain text"* ]]
    [ -z "$(ls "$SITES")" ]
}

@test "a list can come from another command" {
    run "$SCRIPT" --file - <<< "a.lan 10.0.0.1"
    [ "$status" -eq 0 ]
    [ -e "$ENABLED/a.lan" ]
}

@test "sites that differ from the list are kept, and new ones are still added" {
    "$SCRIPT" a.lan 10.0.0.1
    printf 'a.lan 10.0.0.9\nb.lan 10.0.0.2\n' > "$R/list"
    run "$SCRIPT" --file "$R/list" < /dev/null
    [ "$status" -eq 1 ]
    grep -q "10.0.0.1;" "$SITES/a.lan"
    [ -e "$ENABLED/b.lan" ]
    run "$SCRIPT" --file "$R/list" --yes
    [ "$status" -eq 0 ]
    grep -q "10.0.0.9;" "$SITES/a.lan"
}

@test "missing and empty lists are refused" {
    for file in "$R/none" "$R" /dev/null; do
        run "$SCRIPT" --file "$file"
        [ "$status" -eq 1 ]
    done
}

@test "--dry-run changes nothing" {
    "$SCRIPT" a.lan 10.0.0.1
    old_cert old.lan 10
    before=$(state)
    printf 'a.lan 10.0.0.9\nb.lan 10.0.0.2\n' > "$R/list"
    run "$SCRIPT" --file "$R/list" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Would set up b.lan"* ]]
    run "$SCRIPT" --renew a.lan --dry-run
    [[ "$output" == *"Would renew a.lan"* ]]
    [ "$(state)" = "$before" ]
}

# --- renewing ------------------------------------------------------------------------

@test "--renew only replaces what is due, and keeps the names and the config" {
    "$SCRIPT" fresh.lan 10.0.0.1
    "$SCRIPT" due.lan 10.0.0.2 --san also.due.lan
    echo "# my change" >> "$SITES/due.lan"
    EXTRA="extendedKeyUsage=serverAuth" old_cert due.lan 10
    fresh=$(serial fresh.lan)
    conf=$(sha256sum "$SITES/due.lan")

    run "$SCRIPT" --renew
    [ "$status" -eq 0 ]
    [[ "$output" == *"Renewed due.lan"* ]]
    [ "$(serial fresh.lan)" = "$fresh" ]
    [ "$(sha256sum "$SITES/due.lan")" = "$conf" ]
    openssl x509 -in "$(cert due.lan)" -noout -ext subjectAltName | grep -q "DNS:due.lan, DNS:also.due.lan"
    openssl x509 -in "$(cert due.lan)" -noout -checkend $((800 * 86400))

    run "$SCRIPT" --renew
    [[ "$output" == *"Nothing to renew"* ]]
}

@test "--renew replaces certificates from version 2, which Apple devices reject" {
    "$SCRIPT" app.lan 10.0.0.1
    old_cert app.lan 800
    run "$SCRIPT" --renew
    [ "$status" -eq 0 ]
    openssl x509 -in "$(cert app.lan)" -noout -ext extendedKeyUsage | grep -q "Server Authentication"
}

@test "--renew leaves certificates alone that Nginx doesn't use, unless named" {
    old_cert gone.lan 5
    run "$SCRIPT" --renew
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipping gone.lan"* ]]
    run "$SCRIPT" --renew gone.lan
    [[ "$output" == *"Renewed gone.lan"* ]]
}

@test "--renew replaces everything after switching to a new CA" {
    "$SCRIPT" app.lan 10.0.0.1
    make_ca "$BATS_TEST_TMPDIR" 3000
    cp "$BATS_TEST_TMPDIR/ca.crt" "$CA/rootCA.crt"
    cp "$BATS_TEST_TMPDIR/ca.key" "$CA/private/rootCA.key"
    run "$SCRIPT" --renew
    [ "$status" -eq 0 ]
    openssl verify -CAfile "$CA/rootCA.crt" "$(cert app.lan)"
}

@test "--renew refuses a name it doesn't know" {
    "$SCRIPT" app.lan 10.0.0.1
    before=$(state)
    run "$SCRIPT" --renew app.lan nope.lan
    [ "$status" -eq 1 ]
    [ "$(state)" = "$before" ]
}

@test "no certificate outlasts the CA, and --renew says when only a new CA helps" {
    make_ca "$BATS_TEST_TMPDIR" 20
    cp "$BATS_TEST_TMPDIR/ca.crt" "$CA/rootCA.crt"
    cp "$BATS_TEST_TMPDIR/ca.key" "$CA/private/rootCA.key"
    run "$SCRIPT" app.lan 10.0.0.1
    [ "$status" -eq 0 ]
    [[ "$output" == *"Your CA expires in"* ]]
    refute openssl x509 -in "$(cert app.lan)" -noout -checkend $((20 * 86400 + 60))
    before=$(serial app.lan)
    run "$SCRIPT" --renew
    [ "$status" -eq 1 ]
    [[ "$output" == *"--renew-ca"* ]]
    [ "$(serial app.lan)" = "$before" ]
}

@test "--renew-ca keeps existing sites working, with either CA" {
    "$SCRIPT" app.lan 10.0.0.1
    run "$SCRIPT" --renew-ca < /dev/null
    [ "$status" -eq 1 ]
    cmp "$SHARED/ca.crt" "$CA/rootCA.crt"

    echo "CA_DAYS=5000" > "$R/etc/nginx-cert.conf"
    run "$SCRIPT" --renew-ca --yes
    [ "$status" -eq 0 ]
    refute cmp -s "$SHARED/ca.crt" "$CA/rootCA.crt"
    [ "$(openssl x509 -in "$CA/rootCA.crt" -noout -serial)" != "$(openssl x509 -in "$SHARED/ca.crt" -noout -serial)" ]
    openssl verify -CAfile "$CA/rootCA.crt" "$(cert app.lan)"
    "$SCRIPT" --renew app.lan
    openssl verify -CAfile "$SHARED/ca.crt" "$(cert app.lan)"
    cmp "$SHARED/ca.crt" "$CA"/rootCA-until-*.crt
}

@test "a CA key that doesn't belong to the certificate is refused" {
    make_ca "$BATS_TEST_TMPDIR" 100
    cp "$BATS_TEST_TMPDIR/ca.key" "$CA/private/rootCA.key"
    run "$SCRIPT" app.lan 10.0.0.1
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not belong to"* ]]
}

@test "--list shows what needs attention" {
    "$SCRIPT" ok.lan 10.0.0.1 --san more.lan
    old_cert old.lan 5
    mkdir -p "$CA/issued/bad.lan" && echo junk > "$(cert bad.lan)"
    run "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" =~ ok.lan\ .*\ OK\ .*more.lan ]]
    [[ "$output" =~ old.lan\ .*Renew.*not\ used\ by\ Nginx ]]
    [[ "$output" =~ bad.lan\ .*Damaged ]]
    [[ "$output" == *"CA: expires"* ]]
}

# --- schedule and settings ------------------------------------------------------------

@test "--schedule turns a daily check on and off" {
    install -m 755 "$SCRIPT" "$R/usr/local/bin/nginx-cert"
    run "$SCRIPT" --schedule
    [ "$status" -eq 0 ]
    [[ "$output" == *"Schedule: on"* ]]
    grep -q "^ExecStart=.*/usr/local/bin/nginx-cert --renew$" "$R/etc/systemd/system/nginx-cert.service"
    grep -q "^Persistent=true$" "$R/etc/systemd/system/nginx-cert.timer"
    run "$SCRIPT" --schedule off
    [ "$status" -eq 0 ]
    [ -z "$(ls "$R/etc/systemd/system")" ]
    run "$SCRIPT" --schedule status
    [[ "$output" == *"Schedule: off"* ]]
}

@test "--schedule refuses what can't work" {
    run "$SCRIPT" --schedule
    [ "$status" -eq 1 ]
    [[ "$output" == *"Install the script"* ]]
    install -m 755 "$SCRIPT" "$R/usr/local/bin/nginx-cert"
    openssl rsa -aes256 -passout pass:secret -in "$SHARED/ca.key" -out "$CA/private/rootCA.key" 2>/dev/null
    run "$SCRIPT" --schedule
    [ "$status" -eq 1 ]
    [[ "$output" == *"passphrase"* ]]
}

@test "settings are used, whatever editor they came from" {
    printf '# mine\r\nORG="A/B + C"\r\nCOUNTRY=\r\nDAYS_VALID = 100 # short\r\nMAX_UPLOAD=\x2710g\x27\r\nHSTS=no' > "$R/etc/nginx-cert.conf"
    run "$SCRIPT" app.lan 10.0.0.1
    [ "$status" -eq 0 ]
    [[ "$(openssl x509 -in "$(cert app.lan)" -noout -subject)" == *"A/B + C"* ]]
    refute openssl x509 -in "$(cert app.lan)" -noout -checkend $((101 * 86400))
    grep -q "client_max_body_size 10g;" "$SITES/app.lan"
    [ "$(grep -c "Strict-Transport" "$SITES/app.lan")" -eq 0 ]
}

@test "mistakes in the settings are named, and never run as commands" {
    while IFS='|' read -r line message; do
        echo "$line" > "$R/etc/nginx-cert.conf"
        run "$SCRIPT" app.lan 10.0.0.1
        echo "$line: $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"$message"* ]]
    done <<LIST
DAYS=5|line 1 has an unknown setting: DAYS
ORG="x|quote without its pair
DAYS_VALID=900|more than 825
RENEW_DAYS=ten|whole number
KEY_TYPE=dsa|must be ec or rsa
CA_DIR=ca|full path
touch $R/hacked|not in the form
LIST
    [ ! -e "$R/hacked" ]
    echo "ORG=\$(touch $R/hacked)" > "$R/etc/nginx-cert.conf"
    run "$SCRIPT" app.lan 10.0.0.1
    [ ! -e "$R/hacked" ]
}

# --- found by trying to break it --------------------------------------------------------

@test "a journal line that was cut off doesn't spoil the ones before it" {
    "$SCRIPT" app.lan 10.0.0.5
    before=$(state)
    pending="$R/var/lib/nginx-cert/pending"
    mkdir -p "$pending/old"
    cp -a "$(cert app.lan)" "$pending/old/1"
    printf 'restore\t1\t%s\nremove\t-\t/etc/ng' "$(cert app.lan)" > "$pending/journal"
    echo junk > "$(cert app.lan)"
    run "$SCRIPT" app.lan 10.0.0.5
    [ "$status" -eq 0 ]
    [ "$(state)" = "$before" ]
    nothing_pending
}

@test "undoing a cut-off run keeps a copy of later edits" {
    "$SCRIPT" app.lan 10.0.0.5
    pending="$R/var/lib/nginx-cert/pending"
    mkdir -p "$pending/old"
    cp -a "$SITES/app.lan" "$pending/old/1"
    printf 'restore\t1\t%s\n' "$SITES/app.lan" > "$pending/journal"
    echo "# later edit" >> "$SITES/app.lan"
    run "$SCRIPT" --renew
    [ "$status" -eq 0 ]
    grep -q "# later edit" "$R"/var/backups/nginx-cert/app.lan.before-undo.*
}

@test "--renew keeps wildcards and IPv6 addresses, whatever folder it runs in" {
    "$SCRIPT" app.lan 10.0.0.1
    d="$CA/issued/app.lan"
    openssl req -new -key "$d/app.lan.key" -subj "/CN=app.lan" 2>/dev/null |
        openssl x509 -req -CA "$SHARED/ca.crt" -CAkey "$SHARED/ca.key" -set_serial 7 -days 9 -out "$d/app.lan.crt" \
            -extfile <(echo "subjectAltName=DNS:app.lan,DNS:*.lan,IP:fe80::1") 2>/dev/null
    cd "$CA/issued"
    run "$SCRIPT" --renew
    [ "$status" -eq 0 ]
    openssl x509 -in "$(cert app.lan)" -noout -ext subjectAltName | grep -qF "DNS:app.lan, DNS:*.lan, IP Address:FE80:0:0:0:0:0:0:1"
}

@test "--renew leaves a site alone that uses another key, and renews the rest" {
    "$SCRIPT" one.lan 10.0.0.1
    "$SCRIPT" two.lan 10.0.0.2
    old_cert one.lan 5
    old_cert two.lan 5
    cp "$CA/issued/one.lan/one.lan.key" "$R/other.key"
    sed -i "s#ssl_certificate_key .*#ssl_certificate_key $R/other.key;#" "$SITES/one.lan"
    before=$(serial one.lan)
    run "$SCRIPT" --renew
    [ "$status" -eq 1 ]
    [[ "$output" == *"one.lan: its Nginx config uses another key"* ]]
    [[ "$output" == *"Renewed two.lan"* ]]
    [ "$(serial one.lan)" = "$before" ]
}

@test "a damaged or missing certificate is repaired by setting the site up again" {
    "$SCRIPT" app.lan 10.0.0.1
    : > "$(cert app.lan)"
    run "$SCRIPT" app.lan 10.0.0.1 --yes
    [ "$status" -eq 0 ]
    rm "$(cert app.lan)"
    run "$SCRIPT" app.lan 10.0.0.1 --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"its certificate is missing"* ]]
    openssl verify -CAfile "$CA/rootCA.crt" "$(cert app.lan)"
}

@test "--renew keeps the mode that a key had" {
    "$SCRIPT" app.lan 10.0.0.1
    chmod 640 "$CA/issued/app.lan/app.lan.key"
    "$SCRIPT" --renew app.lan
    [ "$(stat -c %a "$CA/issued/app.lan/app.lan.key")" = 640 ]
}

@test "a site that is turned on under another name is recognized" {
    "$SCRIPT" app.lan 10.0.0.1
    mv "$ENABLED/app.lan" "$ENABLED/10-app.lan"
    run "$SCRIPT" app.lan 10.0.0.1
    [ "$status" -eq 0 ]
    run "$SCRIPT" app.lan 10.0.0.2 --yes
    [ "$status" -eq 0 ]
    [ "$(ls "$ENABLED")" = "10-app.lan" ]
}

@test "extra names can be on separate lines" {
    run "$SCRIPT" app.lan 10.0.0.1 --san $'a.lan\nb.lan\r\nc.lan'
    [ "$status" -eq 0 ]
    grep -q "server_name app.lan a.lan b.lan c.lan;" "$SITES/app.lan"
}

@test "works with a CA without a key id, also after renewing it" {
    openssl req -x509 -new -key "$SHARED/ca.key" -days 900 -subj "/CN=Plain" -out "$CA/rootCA.crt" \
        -config <(printf '[req]\ndistinguished_name=d\nx509_extensions=e\n[d]\n[e]\nbasicConstraints=CA:TRUE\nsubjectKeyIdentifier=none\n') 2>/dev/null ||
        openssl req -x509 -new -key "$SHARED/ca.key" -days 900 -subj "/CN=Plain" -out "$CA/rootCA.crt" \
            -config <(printf '[req]\ndistinguished_name=d\nx509_extensions=e\n[d]\n[e]\nbasicConstraints=CA:TRUE\n') 2>/dev/null
    run "$SCRIPT" app.lan 10.0.0.1
    [ "$status" -eq 0 ]
    run "$SCRIPT" --renew-ca --yes
    [ "$status" -eq 0 ]
    openssl verify -CAfile "$CA/rootCA.crt" "$(cert app.lan)"
}

@test "works with a CA that names its own serial number, also after renewing it" {
    openssl req -x509 -new -key "$SHARED/ca.key" -days 900 -subj "/CN=Serial" -out "$CA/rootCA.crt" \
        -config <(printf '[req]\ndistinguished_name=d\nx509_extensions=e\n[d]\n[e]\nbasicConstraints=CA:TRUE\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid:always,issuer:always\n') 2>/dev/null
    "$SCRIPT" --renew-ca --yes
    run "$SCRIPT" app.lan 10.0.0.1
    [ "$status" -eq 0 ]
}
