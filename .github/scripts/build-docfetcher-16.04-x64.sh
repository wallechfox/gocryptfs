#!/bin/bash
# Build DocFetcher 1.1.27 for Ubuntu 16.04 x86_64 (amd64).
# Runs on an x86_64 Ubuntu 24.04 runner; produces Portable and Non-Portable
# bundles with a bundled Zulu 21 x64 JRE and upstream x86_64 SWT 3.126.0.
set -euxo pipefail

ROOT="$PWD"
WORK="$ROOT/.df-work"
OUT="$ROOT/out"
DF_COMMIT=1a22d23a029d2368c821ea39c0ddbcf44f91c202
JRE_URL="https://cdn.azul.com/zulu/bin/zulu21.54.201-ca-jre21.0.13.1-linux_x64.tar.gz"

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

export DEBIAN_FRONTEND=noninteractive
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  openjdk-21-jdk-headless python3 python3-venv python3-pip \
  git curl ca-certificates file zip unzip xz-utils
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
export PATH="$JAVA_HOME/bin:$PATH"
java -version
javac -version
python3 --version

echo "== Fetch DocFetcher source ($DF_COMMIT) =="
# Ensure the JDK 21 just installed is used instead of the runner's preinstalled JDK.
[ -x /usr/lib/jvm/java-21-openjdk-amd64/bin/javac ] || {
  echo "ERROR: JDK 21 not found at /usr/lib/jvm/java-21-openjdk-amd64"; ls -la /usr/lib/jvm; exit 1; }
git clone --depth 1 https://git.code.sf.net/p/docfetcher/code "$WORK/df"
cd "$WORK/df"
HEAD_SHA="$(git rev-parse HEAD)"
echo "HEAD=$HEAD_SHA"
if [ "$HEAD_SHA" != "$DF_COMMIT" ]; then
  git fetch --depth 1 origin "$DF_COMMIT" && git checkout -q FETCH_HEAD
fi
git log -1 --oneline
DF_VER="$(tr -d '\r\n' < current-version.txt)"
echo "DocFetcher version: $DF_VER"

echo "== Fetch Zulu 21 x64 JRE =="
curl -fsSL --retry 3 -o "$WORK/zulu21-jre.tar.gz" "$JRE_URL"
mkdir -p "$WORK/jre"
tar -xzf "$WORK/zulu21-jre.tar.gz" -C "$WORK/jre" --strip-components=1
file "$WORK/jre/bin/java"
"$WORK/jre/bin/java" -version

echo "== Check upstream x86_64 SWT jar (SWT 3.126.0 / Eclipse 4.34) =="
SWT_JAR="lib/swt/swt-4.34-gtk-linux-x86_64.jar"
[ -f "$SWT_JAR" ] || { echo "ERROR: upstream x86_64 SWT jar missing: $SWT_JAR"; exit 1; }
# DocFetcher's build.py rejects Eclipse-signed jars; strip signature files if present.
zip -q -d "$SWT_JAR" \
  'META-INF/ECLIPSE_.SF' 'META-INF/ECLIPSE_.RSA' 'META-INF/ECLIPSE_.DSA' || true
# Upstream x86_64 native libraries are kept as shipped; record their architecture.
file lib/jnotify/libjnotify.so lib/jxgrabkey/libJXGrabKey64.so

echo "== Patch build.py (skip macOS-only steps and uv docs) =="
python3 - <<'PYEOF'
from pathlib import Path
p = Path('build.py')
s = p.read_text(encoding='utf-8')
repls = [
    ('if is_linux or is_macos:\n\tcompile_subproject("macos-launcher")',
     'if is_macos:\n\tcompile_subproject("macos-launcher")'),
    ('subprocess.run(["uv", "run", "python", "build.py"], cwd="doc", check=True)',
     'print("Documentation already built.")'),
    ('if is_linux or is_macos:\n\t# Check for code signing config',
     'if is_macos:\n\t# Check for code signing config'),
]
for old, new in repls:
    if old not in s:
        raise SystemExit('build.py: target snippet not found: %r' % old[:60])
    s = s.replace(old, new)
p.write_text(s, encoding='utf-8', newline='\n')
print('patched build.py')
PYEOF

echo "== Build help documentation =="
python3 -m venv "$WORK/docvenv"
"$WORK/docvenv/bin/pip" install -q "Markdown"
( cd doc && "$WORK/docvenv/bin/python" build.py )

echo "== Rebuild docfetcher-daemon-linux for x86_64 (Ubuntu 16.04 container) =="
# Upstream ships a 32-bit i386 daemon; rebuild it as 64-bit x86_64 (glibc 2.23).
mkdir -p "$WORK/daemon"
if docker run --rm \
     -v "$ROOT":/w \
     -w /w/.df-work/df/src-daemon/linux/src ubuntu:16.04 bash -c '
  set -e
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends build-essential file >/dev/null
  g++ -O2 -std=gnu++11 -o /w/.df-work/daemon/docfetcher-daemon-linux-x64 *.cpp -lpthread
  file /w/.df-work/daemon/docfetcher-daemon-linux-x64
'; then
  cp "$WORK/daemon/docfetcher-daemon-linux-x64" dist/daemon/docfetcher-daemon-linux
  file dist/daemon/docfetcher-daemon-linux
else
  echo "ERROR: x86_64 daemon build failed"
  exit 1
fi

echo "== Configure build-jre.txt =="
cat > build-jre.txt <<EOF
jre_linux=$WORK/jre
jre_macos=$WORK/jre
EOF
cat build-jre.txt

echo "== Run build.py =="
python3 build.py

if [ ! -f build/classes/net/sourceforge/docfetcher/gui/Application.class ]; then
  echo "ERROR: javac compilation failed (Application.class missing)"
  exit 1
fi

echo "== Verify outputs =="
ls -lh build/
cp build/DocFetcher-*.zip "$OUT/"
ls -lh "$OUT"

python3 - "$OUT" "$DF_VER" <<'PYEOF'
import glob, sys, zipfile, os
out, ver = sys.argv[1], sys.argv[2]
for zpath in sorted(glob.glob(os.path.join(out, 'DocFetcher-*.zip'))):
    z = zipfile.ZipFile(zpath)
    names = z.namelist()
    print('==', os.path.basename(zpath), 'entries', len(names))
    for n in names:
        if n.endswith(('jre/bin/java', 'jre/lib/server/libjvm.so', 'docfetcher-daemon-linux', 'DocFetcher.sh')):
            print('  ', n)
        if '/lib/' in n and n.endswith('.so') and 'jre/' not in n:
            print('  NATIVE:', n)
        if n.endswith('.jar') and 'swt' in os.path.basename(n).lower():
            print('   SWT:', n)
PYEOF

echo "== Smoke test in Ubuntu 16.04 x86_64 container (Xvfb) =="
SMOKE_DIR="$WORK/app-test"
rm -rf "$SMOKE_DIR"
mkdir -p "$SMOKE_DIR"
unzip -q "$OUT/DocFetcher-${DF_VER}-Linux-64bit-Portable.zip" -d "$SMOKE_DIR"
APP_REL="DocFetcher-${DF_VER}-Linux-64bit-Portable"
set +e
docker run --rm \
  -v "$SMOKE_DIR/$APP_REL":/app:ro \
  ubuntu:16.04 bash -c '
    set -x
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      xvfb xauth libgtk-3-0 libgl1-mesa-glx libglu1-mesa libxtst6 libxrender1 \
      libxi6 libxext6 libxfixes3 libcairo-gobject2 libatk1.0-0 libpango-1.0-0 \
      libgdk-pixbuf2.0-0 libsm6 libice6 libx11-6 fonts-dejavu-core ca-certificates file >/dev/null
    cp -a /app /tmp/app
    chmod -R a+rX /tmp/app
    mkdir -p /tmp/dfhome
    ls -la /tmp/app
    ls -la /tmp/app/indexes || true
    file /tmp/app/jre/bin/java /tmp/app/jre/lib/server/libjvm.so \
      /tmp/app/lib/libjnotify.so /tmp/app/lib/libJXGrabKey64.so \
      /tmp/app/docfetcher-daemon-linux
    cd /tmp/app
    chmod +x DocFetcher.sh jre/bin/java docfetcher-daemon-linux 2>/dev/null || true
    HOME=/tmp/dfhome timeout 30s xvfb-run -a ./DocFetcher.sh > /tmp/df.log 2>&1
    rc=$?
    echo "DocFetcher exit code: $rc"
    echo "----- log -----"
    cat /tmp/df.log
    echo "----- end log -----"
    if [ "$rc" -eq 124 ]; then
      echo "SMOKE: app stayed alive for 30s"
      exit 0
    fi
    echo "SMOKE: app exited early/crashed (rc=$rc)"
    exit 1
  ' 2>&1 | tee "$OUT/SMOKE-TEST.txt"
SMOKE_RC="${PIPESTATUS[0]}"
set -e
echo "smoke_rc=$SMOKE_RC"
if [ "$SMOKE_RC" -ne 0 ]; then
  echo "ERROR: Ubuntu 16.04 smoke test failed"
  exit 1
fi
if grep -q "UnsatisfiedLinkError\|Exception in thread" "$OUT/SMOKE-TEST.txt"; then
  echo "ERROR: runtime exception/UnsatisfiedLinkError found in smoke test log"
  exit 1
fi

cat > "$OUT/BUILD-INFO.txt" <<EOF
DocFetcher ${DF_VER} - Ubuntu 16.04 x86_64 (amd64)
Source commit: ${DF_COMMIT}
Built (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)
Runner: $(uname -a)
JDK: $(javac -version 2>&1)
JRE bundled: Zulu 21.0.13.1 (jre21.0.13.1-ca, linux x64, glibc >= 2.17)
SWT: upstream lib/swt/swt-4.34-gtk-linux-x86_64.jar (SWT 3.126.0, x86_64)
Native libraries: x86_64 libjnotify.so + libJXGrabKey64.so (upstream, unchanged);
 docfetcher-daemon-linux rebuilt as x86_64 in Ubuntu 16.04 container (upstream was i386).
Smoke test: Portable bundle launched under Xvfb in ubuntu:16.04 x86_64 container;
 stayed alive 30 s, no UnsatisfiedLinkError / uncaught exception.
EOF
ls -lh "$OUT"
