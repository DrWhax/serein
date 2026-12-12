#!/bin/bash
# Builds Signal-Desktop/packages/mock-server (upstream's in-tree mock server, the one
# Signal Desktop's own ts/test-mock suite runs) for SignalCore's integration tests.
#
# Signal-Desktop/ stays a read-only reference: the package is copied to
# Tests/MockServer/.mock-server, its dependencies are installed with npm (upstream
# uses pnpm, whose engines pin rejects this machine's Node), and it is compiled with
# its own build script (protopiler + tsc). Tests/MockServer depends on it via file:.
set -euo pipefail
cd "$(dirname "$0")/.."
desktop_checkout=${SIGNAL_DESKTOP_CHECKOUT:-Signal-Desktop}
src="$desktop_checkout/packages/mock-server"
dst=Tests/MockServer/.mock-server
# The copy drops TypeScript's emitted files during each synchronization. Drop its
# incremental build record too, so a rebuilt fixture emits all JavaScript again.
rsync -a --delete --exclude node_modules --filter='H *.tsbuildinfo' "$src/" "$dst/"
# Apple's TLS policy (URLSession, used for the storage service and CDN) rejects upstream's
# leaf certificate: 100-year validity and no serverAuth extended key usage (Chromium and
# rustls accept it). Re-issue the leaf from the mock's own CA, whose key and passphrase
# ship with the package (certs/Makefile), with 397 days and EKU serverAuth. The CA, and
# with it every trust anchor the tests pin, is unchanged.
certs="$dst/certs"
ext="$certs/leaf-ext.cnf"
cat > "$ext" <<'EXT'
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1,IP:::1,DNS:localhost
EXT
openssl x509 -req -in "$certs/csr.pem" -CA "$certs/ca-cert.pem" -CAkey "$certs/ca-key.pem" -passin pass:password \
  -CAserial "$certs/ca-cert.srl" -days 397 -sha256 -extfile "$ext" -out "$certs/cert.pem"
cat "$certs/cert.pem" "$certs/ca-cert.pem" > "$certs/full-cert.pem"
# A second leaf for the link-preview test site the harness serves behind its CONNECT proxy
# (link previews refuse localhost and other excluded names, so it uses *.signalsafe.app).
cat > "$certs/preview-ext.cnf" <<'EXT'
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:*.signalsafe.app,DNS:signalsafe.app
EXT
openssl x509 -req -in "$certs/csr.pem" -CA "$certs/ca-cert.pem" -CAkey "$certs/ca-key.pem" -passin pass:password \
  -CAserial "$certs/ca-cert.srl" -days 397 -sha256 -extfile "$certs/preview-ext.cnf" -out "$certs/preview-cert.pem"
# ringrtc reads a call link with GET {sfu}/v1/call-link (no trailing slash); the mock
# registers '/v1/call-link/', so such reads fell through to the storage routes' auth (401).
sed -i '' "s|get('/v1/call-link/'|get('/v1/call-link'|" "$dst/src/server/http.ts"
# Desktop's mock now registers only the gRPC pre-key upload/count endpoints.
# Restore the WebSocket routes used by Serein on the disposable test copy.
if ! grep -q "'/v2/keys'" "$dst/src/server/ws/connection.ts"; then
    patch -d "$dst" -p1 < Tests/MockServer/prekey-routes.patch
fi
# The mock's own older Quote omits the group of a private reply.
if ! grep -q 'optional bytes groupId = 9;' "$dst/protos/SignalService.proto"; then
    sed -i '' '/optional bytes authorAciBinary = 8;/a\
    optional bytes groupId = 9;
' "$dst/protos/SignalService.proto"
fi
# Pin every dependency to the exact version in upstream's pnpm-lock.yaml (workspace
# links keep their published version), so npm resolves what upstream tests with.
python3 -I - "$dst/package.json" "$desktop_checkout/pnpm-lock.yaml" <<'PY'
import json, re, sys
from pathlib import Path
pkg_path, lock_path = sys.argv[1], sys.argv[2]
pkg = json.load(open(pkg_path))
lock = open(lock_path).read()
block = re.search(r"^  packages/mock-server:\n(.*?)(?=^  \S)", lock, re.S | re.M).group(1)
pins = {m.group(1): m.group(2) for m in re.finditer(r"^      '?([^':\n]+)'?:\n        specifier: .*\n        version: ([^\s(]+)", block, re.M)}
for section in ("dependencies", "devDependencies"):
    for name in pkg.get(section, {}):
        v = pins.get(name)
        if v and v.startswith("link:") and pkg[section][name].startswith("workspace:"):
            # npm needs the published version of local packages such as @signalapp/types.
            manifest = Path(lock_path).parent / "packages/mock-server" / v.removeprefix("link:") / "package.json"
            pkg[section][name] = json.loads(manifest.read_text())["version"]
        elif v and not v.startswith("link:"):
            pkg[section][name] = v
pkg.pop("pnpm", None)
pkg.pop("packageManager", None)
json.dump(pkg, open(pkg_path, "w"), indent=2)
print("pinned", sum(1 for n in pins if not pins[n].startswith("link:")), "dependencies from pnpm-lock.yaml")
PY
(cd "$dst" && npm install --no-audit --no-fund --ignore-scripts --loglevel=error && npm run build --silent)
# Once built, the copy needs only its runtime dependencies. Its devDependencies (mocha,
# typescript, @types/*) would otherwise be resolved into Tests/MockServer's lockfile too,
# along with mocha's transitive glob/minimatch/diff/serialize-javascript, which nothing
# here runs. The build script goes too, so the install below does not rebuild without tsc.
python3 -I - "$dst/package.json" <<'PY'
import json, sys
p = sys.argv[1]
pkg = json.load(open(p))
pkg.pop("devDependencies", None)
pkg.get("scripts", {}).pop("prepare", None)
json.dump(pkg, open(p, "w"), indent=2)
PY
(cd Tests/MockServer && npm install --no-audit --no-fund --loglevel=error)
node -e "const p=require('./Tests/MockServer/node_modules/@signalapp/mock-server/package.json'); console.log('mock-server', p.version, 'from', require('fs').realpathSync('./Tests/MockServer/node_modules/@signalapp/mock-server'))"
