#!/usr/bin/env bash
#
# test-refresh-cert.sh — exercise go-jupyter-refresh-cert away from the box.
#
# Runs the helper as the current user against a temporary directory: it
# generates its own certificates and certbot-shaped bundles, starts an
# `openssl s_server` that stands in for Caddy (it holds a certificate in
# memory until restarted, as Caddy does), and puts stubs for `aws`, `caddy`
# and `systemctl` first on PATH. The helper's GO_JUPYTER_CERT_* variables
# point it at the temporary paths and port. Nothing outside the temporary
# directory is written.
#
# Usage: scripts/test-refresh-cert.sh scripts/go-jupyter-refresh-cert
# Exit 0 when every check passes; each failed check prints a FAIL line.
#
set -uo pipefail
HELPER="$1"
T="$(mktemp -d)"; trap 'kill $(cat "$T/server.pid" 2>/dev/null) 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/dest" "$T/stage"
PORT=$(( 20000 + RANDOM % 20000 ))
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok   $1"; else FAIL=$((FAIL+1)); echo "  FAIL $1: got '$2', wanted '$3'"; fi; }

mkcert() {  # name days host  -> $T/certs/name.{crt,key} and a certbot-shaped bundle $T/name.tar.gz
    mkdir -p "$T/certs" "$T/b-$1/live/example.test" "$T/b-$1/archive/example.test"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days "$2" \
        -subj "/CN=$3" -addext "subjectAltName=DNS:*.$3,DNS:$3" \
        -keyout "$T/certs/$1.key" -out "$T/certs/$1.crt" 2>/dev/null
    cp "$T/certs/$1.crt" "$T/b-$1/archive/example.test/fullchain1.pem"
    cp "$T/certs/$1.key" "$T/b-$1/archive/example.test/privkey1.pem"
    ln -sf ../../archive/example.test/fullchain1.pem "$T/b-$1/live/example.test/fullchain.pem"
    ln -sf ../../archive/example.test/privkey1.pem "$T/b-$1/live/example.test/privkey.pem"
    tar czf "$T/$1.tar.gz" -C "$T/b-$1" live archive
}
mkcert old 30 example.test; mkcert new 90 example.test; mkcert soon 5 example.test; mkcert other 90 elsewhere.test
# a bundle whose key belongs to another certificate
mkdir -p "$T/b-mismatch"; cp -a "$T/b-new/." "$T/b-mismatch/"; cp "$T/certs/old.key" "$T/b-mismatch/archive/example.test/privkey1.pem"
tar czf "$T/mismatch.tar.gz" -C "$T/b-mismatch" live archive
# a bundle whose certificate expired a moment ago
mkcert dead 30 example.test
mkdir -p "$T/ca/new"; : > "$T/ca/index.txt"; echo 01 > "$T/ca/serial"
cat > "$T/ca/ca.cnf" <<EOF
[ca]
default_ca = d
[d]
dir = $T/ca
database = $T/ca/index.txt
new_certs_dir = $T/ca/new
serial = $T/ca/serial
default_md = sha256
policy = p
x509_extensions = ext
[p]
commonName = supplied
[ext]
subjectAltName = DNS:*.example.test,DNS:example.test
EOF
openssl req -new -key "$T/certs/dead.key" -subj "/CN=example.test" -out "$T/ca/dead.csr" 2>/dev/null
openssl ca -batch -selfsign -config "$T/ca/ca.cnf" -keyfile "$T/certs/dead.key" -in "$T/ca/dead.csr" \
    -startdate 20250101000000Z -enddate 20250401000000Z -out "$T/certs/dead.crt" 2>/dev/null
openssl x509 -in "$T/certs/dead.crt" -out "$T/b-dead/archive/example.test/fullchain1.pem"
tar czf "$T/dead.tar.gz" -C "$T/b-dead" live archive
echo "fixture check: the 'dead' certificate ends $(openssl x509 -in "$T/b-dead/archive/example.test/fullchain1.pem" -noout -enddate)"

printf 'hub.example.test {\n    tls x y\n    reverse_proxy 127.0.0.1:8000\n}\n' > "$T/Caddyfile"
cat > "$T/bin/aws" <<EOF
#!/bin/bash
[ -n "\${FAKE_AWS_FAIL:-}" ] && { echo "fatal error: An error occurred (403) when calling the HeadObject operation: Forbidden" >&2; exit 1; }
cat "\$FAKE_BUNDLE"
EOF
cat > "$T/bin/caddy" <<EOF
#!/bin/bash
echo "caddy \$*" >> "$T/calls"; [ "\${FAKE_VALIDATE_RC:-0}" = 0 ] && echo "Valid configuration" || { echo "Error: loading certificates: bad pair"; exit 1; }
EOF
start_server() {
    kill "$(cat "$T/server.pid" 2>/dev/null)" 2>/dev/null; sleep 0.3
    openssl s_server -accept "127.0.0.1:$PORT" -cert "$T/dest/fullchain.pem" -key "$T/dest/privkey.pem" -www -quiet >/dev/null 2>&1 &
    echo $! > "$T/server.pid"; sleep 0.7
}
cat > "$T/bin/systemctl" <<EOF
#!/bin/bash
echo "systemctl \$*" >> "$T/calls"
case "\$1" in
  is-active) [ -n "\${FAKE_CADDY_DOWN:-}" ] && exit 3; exit 0 ;;
  reload) [ "\${FAKE_RELOAD_WORKS:-1}" = 1 ] || exit 0 ;;
esac
kill "\$(cat "$T/server.pid")" 2>/dev/null; sleep 0.3
openssl s_server -accept "127.0.0.1:$PORT" -cert "$T/dest/fullchain.pem" -key "$T/dest/privkey.pem" -www -quiet >/dev/null 2>&1 &
echo \$! > "$T/server.pid"; sleep 0.7
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" GO_JUPYTER_CERT_DIR="$T/dest" GO_JUPYTER_CADDYFILE="$T/Caddyfile" GO_JUPYTER_CERT_OWNER="$(id -un)" \
       GO_JUPYTER_CERT_PROBE="127.0.0.1:$PORT" GO_JUPYTER_CERT_STAGE="$T/stage" \
       GO_JUPYTER_WILDCARD_CERT_S3_URI=s3://bucket/bundle.tar.gz GO_JUPYTER_CERT_DOMAIN=example.test
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2; }
served() { echo | timeout 5 openssl s_client -connect "127.0.0.1:$PORT" -servername hub.example.test 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
install_pair() { cp "$T/certs/$1.crt" "$T/dest/fullchain.pem"; cp "$T/certs/$1.key" "$T/dest/privkey.pem"; chmod 600 "$T/dest/privkey.pem"; rm -f "$T/dest/"*.previous; }
run() { : > "$T/calls"; FAKE_BUNDLE="$T/$1.tar.gz" "${@:2}" bash "$HELPER" > "$T/out" 2>&1; echo $?; }
calls() { grep -c "$1" "$T/calls" || true; }

echo "1. bundle equals the installed certificate"
install_pair new; start_server
ok "exit" "$(run new env)" 0; ok "no reload" "$(calls 'systemctl reload')" 0; ok "says current" "$(grep -c 'current: valid until' "$T/out")" 1

echo "2. newer bundle, reload works"
install_pair old; start_server
ok "exit" "$(run new env)" 0; ok "installed is new" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/new.crt")"
ok "previous kept" "$(fp "$T/dest/fullchain.pem.previous")" "$(fp "$T/certs/old.crt")"; ok "key mode" "$(stat -c %a "$T/dest/privkey.pem")" 600
ok "one reload" "$(calls 'systemctl reload')" 1; ok "no restart" "$(calls 'systemctl restart')" 0; ok "served is new" "$(served)" "$(fp "$T/certs/new.crt")"
ok "nothing left in staging" "$(ls "$T/stage" | wc -l)" 0

echo "3. newer bundle, reload changes nothing, restart does"
install_pair old; start_server
ok "exit" "$(run new env FAKE_RELOAD_WORKS=0)" 0; ok "one restart" "$(calls 'systemctl restart')" 1; ok "served is new" "$(served)" "$(fp "$T/certs/new.crt")"

echo "4. bundle older than the installed certificate"
install_pair new; start_server
ok "exit" "$(run old env)" 0; ok "installed unchanged" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/new.crt")"; ok "says left alone" "$(grep -c 'left alone' "$T/out")" 1

echo "5. bundle key does not match its certificate"
install_pair old; start_server
ok "exit" "$(run mismatch env)" 2; ok "reason" "$(grep -c 'key does not match its certificate' "$T/out")" 1; ok "installed unchanged" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/old.crt")"; ok "no signal" "$(calls 'systemctl re')" 0

echo "6. bundle certificate has expired (nothing installed yet)"
rm -f "$T/dest/"*
ok "exit" "$(run dead env FAKE_CADDY_DOWN=1)" 2; ok "reason" "$(grep -c 'certificate has expired' "$T/out")" 1; ok "nothing installed" "$(ls "$T/dest" | wc -l)" 0

echo "7. bundle certificate does not cover the site"
install_pair old; start_server
ok "exit" "$(run other env)" 2; ok "reason" "$(grep -c 'does not cover hub.example.test' "$T/out")" 1; ok "installed unchanged" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/old.crt")"

echo "8. the fetch fails"
ok "exit" "$(run new env FAKE_AWS_FAIL=1)" 2; ok "installed unchanged" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/old.crt")"; ok "names the error" "$(grep -c 'could not fetch' "$T/out")" 1

echo "9. installed certificate is close to expiry and the bundle has nothing newer"
install_pair soon; start_server
ok "exit" "$(run soon env)" 1; ok "says so" "$(grep -c 'expires in' "$T/out")" 1

echo "10. files are current but the server holds an older certificate"
install_pair old; start_server; install_pair new
ok "exit" "$(run new env)" 0; ok "one reload" "$(calls 'systemctl reload')" 1; ok "served is new" "$(served)" "$(fp "$T/certs/new.crt")"

echo "11. dry run with a newer bundle"
install_pair old; start_server
: > "$T/calls"; FAKE_BUNDLE="$T/new.tar.gz" bash "$HELPER" --dry-run > "$T/out" 2>&1; rc=$?
ok "exit" "$rc" 0; ok "says would install" "$(grep -c 'would install' "$T/out")" 1; ok "installed unchanged" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/old.crt")"; ok "no calls" "$(wc -l < "$T/calls")" 0

echo "12. caddy rejects the configuration with the new pair"
install_pair old; start_server
ok "exit" "$(run new env FAKE_VALIDATE_RC=1)" 2; ok "reason" "$(grep -c 'caddy rejects its configuration' "$T/out")" 1; ok "previous pair back" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/old.crt")"; ok "no signal" "$(calls 'systemctl re')" 0

echo "13. first install with caddy not running"
rm -f "$T/dest/"*
ok "exit" "$(run new env FAKE_CADDY_DOWN=1)" 0; ok "installed is new" "$(fp "$T/dest/fullchain.pem")" "$(fp "$T/certs/new.crt")"; ok "no signal" "$(calls 'systemctl re')" 0

echo "14. configuration missing"
ok "exit" "$(: > "$T/calls"; env -u GO_JUPYTER_CERT_DOMAIN bash "$HELPER" > "$T/out" 2>&1; echo $?)" 2; ok "reason" "$(grep -c 'must both be set' "$T/out")" 1

echo; echo "passed $PASS, failed $FAIL"; [ "$FAIL" -eq 0 ]
