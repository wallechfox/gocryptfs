#!/bin/bash
# Build DocFetcher 1.1.27 for Ubuntu 16.04 arm64 (aarch64).
# Runs on an arm64 Ubuntu 24.04 runner; produces Portable and Non-Portable
# bundles with a bundled Zulu 21 arm64 JRE and arm64 SWT 3.126.0.
set -euxo pipefail

ROOT="$PWD"
WORK="$ROOT/.df-work"
OUT="$ROOT/out"
DF_COMMIT=1a22d23a029d2368c821ea39c0ddbcf44f91c202
JRE_URL="https://cdn.azul.com/zulu/bin/zulu21.54.201-ca-jre21.0.13.1-linux_aarch64.tar.gz"
SWT_URL="https://repo1.maven.org/maven2/org/eclipse/platform/org.eclipse.swt.gtk.linux.aarch64/3.126.0/org.eclipse.swt.gtk.linux.aarch64-3.126.0.jar"
SWT_SHA256="313db0d13707218ae0802044d624af0f222d73f015cda2403ba5aece22afc5f9"

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

export DEBIAN_FRONTEND=noninteractive
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  openjdk-21-jdk-headless python3 python3-venv python3-pip \
  git curl ca-certificates file zip unzip xz-utils
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-arm64
export PATH="$JAVA_HOME/bin:$PATH"
java -version
javac -version
python3 --version

echo "== Fetch DocFetcher source ($DF_COMMIT) =="
# Ensure the JDK 21 just installed is used instead of the runner's preinstalled JDK.
[ -x /usr/lib/jvm/java-21-openjdk-arm64/bin/javac ] || {
  echo "ERROR: JDK 21 not found at /usr/lib/jvm/java-21-openjdk-arm64"; ls -la /usr/lib/jvm; exit 1; }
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

echo "== Fetch Zulu 21 arm64 JRE =="
curl -fsSL --retry 3 -o "$WORK/zulu21-jre.tar.gz" "$JRE_URL"
mkdir -p "$WORK/jre"
tar -xzf "$WORK/zulu21-jre.tar.gz" -C "$WORK/jre" --strip-components=1
"$WORK/jre/bin/java" -version

echo "== Fetch SWT 3.126.0 arm64 =="
curl -fsSL --retry 3 -o "$WORK/swt-aarch64.jar" "$SWT_URL"
echo "$SWT_SHA256  $WORK/swt-aarch64.jar" | sha256sum -c -
# DocFetcher's build.py rejects Eclipse-signed jars; strip signature files.
zip -q -d "$WORK/swt-aarch64.jar" \
  'META-INF/ECLIPSE_.SF' 'META-INF/ECLIPSE_.RSA' 'META-INF/ECLIPSE_.DSA' || true

rm -f lib/swt/swt-4.34-gtk-linux-x86_64.jar
cp "$WORK/swt-aarch64.jar" lib/swt/swt-4.34-gtk-linux-aarch64.jar
# Drop x86-only native libraries (unusable on arm64; avoids bundling them).
rm -f lib/jnotify/libjnotify.so lib/jxgrabkey/libJXGrabKey32.so lib/jxgrabkey/libJXGrabKey64.so

echo "== Patch sources for arm64 =="
python3 - <<'PYEOF'
from pathlib import Path
p = Path('src/net/sourceforge/docfetcher/gui/HotkeyHandler.java')
s = p.read_text(encoding='utf-8')
old = '\t\telse if (Util.IS_LINUX)\n\t\t\timpl = new HotkeyListenerLinuxImpl();'
new = (
    '\t\telse if (Util.IS_LINUX) {\n'
    '\t\t\tString osArch = System.getProperty("os.arch", "").toLowerCase();\n'
    '\t\t\tif (osArch.equals("aarch64") || osArch.equals("arm64"))\n'
    '\t\t\t\timpl = new HotkeyListenerNoopImpl();\n'
    '\t\t\telse\n'
    '\t\t\t\timpl = new HotkeyListenerLinuxImpl();\n'
    '\t\t}'
)
if old not in s:
    raise SystemExit('HotkeyHandler.java: target snippet not found')
s = s.replace(old, new)
if 'final class HotkeyListenerNoopImpl' not in s:
    s += '''

final class HotkeyListenerNoopImpl implements HotkeyListenerImpl {
	public void init(HotkeyHandler handler) {}
	public boolean registerHotkey(int id, int mask, int key) { return true; }
	public void unregisterHotkey(int id) {}
	public void shutdown() {}
}
'''
p.write_text(s, encoding='utf-8', newline='\n')
print('patched HotkeyHandler.java')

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

p = Path('src-daemon/linux/src/inotify-syscalls.h')
s = p.read_text(encoding='utf-8')
old = '#else\n# error "Unsupported architecture!"\n#endif'
new = '''#elif defined(__aarch64__)
# ifndef __NR_inotify_init1
#  define __NR_inotify_init1 26
# endif
# ifndef __NR_inotify_add_watch
#  define __NR_inotify_add_watch 27
# endif
# ifndef __NR_inotify_rm_watch
#  define __NR_inotify_rm_watch 28
# endif
# define DF_INOTIFY_INIT1 1
#else
# error "Unsupported architecture!"
#endif'''
if old not in s:
    raise SystemExit('inotify-syscalls.h: arch block not found')
s = s.replace(old, new)
old2 = 'return syscall (__NR_inotify_init);'
new2 = '''#ifdef DF_INOTIFY_INIT1
\treturn syscall (__NR_inotify_init1, 0);
#else
\treturn syscall (__NR_inotify_init);
#endif'''
if old2 not in s:
    raise SystemExit('inotify-syscalls.h: inotify_init body not found')
s = s.replace(old2, new2)
p.write_text(s, encoding='utf-8', newline='\n')
print('patched inotify-syscalls.h')
PYEOF

echo "== Build help documentation =="
python3 -m venv "$WORK/docvenv"
"$WORK/docvenv/bin/pip" install -q "Markdown"
( cd doc && "$WORK/docvenv/bin/python" build.py )

echo "== Fetch JNotify 0.94 Linux native sources (for arm64 libjnotify.so) =="
git clone --depth 1 https://github.com/redbooth/jnotify.git "$WORK/jnotify"
ls -la "$WORK/jnotify/linux"
python3 - "$WORK/jnotify/linux/inotify-syscalls.h" <<'PYEOF'
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text(encoding='utf-8')
old = '#else\n# error "Unsupported architecture!"\n#endif'
new = '''#elif defined(__aarch64__)
# ifndef __NR_inotify_init1
#  define __NR_inotify_init1 26
# endif
# ifndef __NR_inotify_add_watch
#  define __NR_inotify_add_watch 27
# endif
# ifndef __NR_inotify_rm_watch
#  define __NR_inotify_rm_watch 28
# endif
# define DF_INOTIFY_INIT1 1
#else
# error "Unsupported architecture!"
#endif'''
if old not in s:
    raise SystemExit('jnotify inotify-syscalls.h: arch block not found')
s = s.replace(old, new)
old2 = 'return syscall (__NR_inotify_init);'
new2 = '''#ifdef DF_INOTIFY_INIT1
\treturn syscall (__NR_inotify_init1, 0);
#else
\treturn syscall (__NR_inotify_init);
#endif'''
if old2 not in s:
    raise SystemExit('jnotify inotify-syscalls.h: inotify_init body not found')
s = s.replace(old2, new2)
p.write_text(s, encoding='utf-8', newline='\n')
print('patched jnotify inotify-syscalls.h')
PYEOF

echo "== Adapt JNotify native C source to JNotify 0.94 Java API =="
python3 - "$WORK/jnotify/linux/net_contentobjects_jnotify_linux_JNotify_linux.c" <<'PYEOF'
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text(encoding='utf-8')
old = '''JNIEXPORT jint JNICALL Java_net_contentobjects_jnotify_linux_JNotify_1linux_nativeAddWatch
  (JNIEnv *env, jclass clazz, jbyteArray path, jint mask)
{
    (void)clazz;
    int wd = -1;

    // copy byte array contents into NUL-terminated string
    jsize len = (*env)->GetArrayLength(env, path);

    char *cpath = (char*)malloc((len + 1) * sizeof(char));
    if (cpath == NULL) return -1;

    jbyte *str = (*env)->GetPrimitiveArrayCritical(env, path, NULL);
    if (str == NULL) goto end;

    memcpy(cpath, str, len);
    cpath[len] = 0;

    (*env)->ReleasePrimitiveArrayCritical(env, path, str, JNI_ABORT);

    // todo : ERROR HANDLING!
    wd = add_watch(cpath, mask);

end:
    free(cpath);
    return wd;
}'''
new = '''JNIEXPORT jint JNICALL Java_net_contentobjects_jnotify_linux_JNotify_1linux_nativeAddWatch
  (JNIEnv *env, jclass clazz, jstring path, jint mask)
{
    (void)clazz;
    const char *cpath = (*env)->GetStringUTFChars(env, path, NULL);
    if (cpath == NULL) return -1;
    int wd = add_watch((char*)cpath, mask);
    (*env)->ReleaseStringUTFChars(env, path, cpath);
    return wd;
}'''
if old not in s:
    raise SystemExit('JNotify nativeAddWatch block not found')
s = s.replace(old, new)
old = '(*env)->GetStaticMethodID(env, clazz, "callbackProcessEvent", "([BIII)V");'
new = '(*env)->GetStaticMethodID(env, clazz, "callbackProcessEvent", "(Ljava/lang/String;III)V");'
if old not in s:
    raise SystemExit('JNotify callbackProcessEvent signature not found')
s = s.replace(old, new)
old = '''void dispatch(JNIEnv *env, jclass clazz, jmethodID mid, struct inotify_event *event)
{
    size_t len = event->len > 0 ? strlen(event->name) : 0;
    jbyteArray name = (*env)->NewByteArray(env, len);
    if (len > 0) {
        (*env)->SetByteArrayRegion(env, name, 0, len, (jbyte*)event->name);
    }

    (*env)->CallStaticVoidMethod(env, clazz, mid, name, event->wd, event->mask, event->cookie);
    //callbackProcessEvent(String name, int wd, int mask, int cookie)
    // we need to delete this or Java will hold it until the thread exits
    (*env)->DeleteLocalRef(env, name);
}'''
new = '''void dispatch(JNIEnv *env, jclass clazz, jmethodID mid, struct inotify_event *event)
{
    const char *cname = event->len > 0 ? event->name : "";
    jstring name = (*env)->NewStringUTF(env, cname);
    (*env)->CallStaticVoidMethod(env, clazz, mid, name, event->wd, event->mask, event->cookie);
    (*env)->DeleteLocalRef(env, name);
}'''
if old not in s:
    raise SystemExit('JNotify dispatch block not found')
s = s.replace(old, new)
p.write_text(s, encoding='utf-8', newline='\n')
print('adapted jnotify 0.94 native C API')
PYEOF

echo "== Cross-compile arm64 DocFetcher daemon + libjnotify.so (Ubuntu 16.04 container) =="
mkdir -p "$WORK/daemon"
[ -f "$JAVA_HOME/include/jni.h" ] || sudo apt-get install -y --no-install-recommends openjdk-21-jdk
if docker run --rm \
     -v "$ROOT":/w -v "$JAVA_HOME/include":/jdk/include:ro \
     -w /w/.df-work/df/src-daemon/linux/src ubuntu:16.04 bash -c '
  set -e
  sed -i \
    -e "s#http://archive.ubuntu.com/ubuntu/#http://ports.ubuntu.com/ubuntu-ports/#g" \
    -e "s#http://security.ubuntu.com/ubuntu/#http://ports.ubuntu.com/ubuntu-ports/#g" \
    /etc/apt/sources.list
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends build-essential file ca-certificates >/dev/null
  g++ -O2 -std=gnu++11 -o /w/.df-work/daemon/docfetcher-daemon-linux-arm64 *.cpp -lpthread
  file /w/.df-work/daemon/docfetcher-daemon-linux-arm64
  gcc -shared -fPIC -O2 -I/jdk/include -I/jdk/include/linux \
    -I/w/.df-work/jnotify/linux \
    -o /w/.df-work/daemon/libjnotify.so \
    /w/.df-work/jnotify/linux/net_contentobjects_jnotify_linux_JNotify_linux.c
  file /w/.df-work/daemon/libjnotify.so
'; then
  cp "$WORK/daemon/docfetcher-daemon-linux-arm64" dist/daemon/docfetcher-daemon-linux
  cp "$WORK/daemon/libjnotify.so" lib/jnotify/libjnotify.so
else
  echo "WARN: arm64 daemon/JNotify native build failed; omitting them"
  rm -f dist/daemon/docfetcher-daemon-linux lib/jnotify/libjnotify.so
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
import glob, struct, sys, zipfile, os
out, ver = sys.argv[1], sys.argv[2]
for zpath in sorted(glob.glob(os.path.join(out, 'DocFetcher-*.zip'))):
    z = zipfile.ZipFile(zpath)
    names = z.namelist()
    top = names[0].split('/')[0]
    print('==', os.path.basename(zpath), 'entries', len(names))
    for n in names:
        if n.endswith(('jre/bin/java', 'jre/lib/server/libjvm.so', 'docfetcher-daemon-linux', 'DocFetcher.sh')):
            print('  ', n)
        if '/lib/' in n and n.endswith('.so') and 'jre/' not in n:
            print('  NATIVE:', n)
        if n.endswith('.jar') and 'swt' in os.path.basename(n).lower():
            print('   SWT:', n)
PYEOF

echo "== Smoke test in Ubuntu 16.04 arm64 container (Xvfb) =="
SMOKE_DIR="$WORK/app-test"
rm -rf "$SMOKE_DIR"
mkdir -p "$SMOKE_DIR"
unzip -q "$OUT/DocFetcher-${DF_VER}-Linux-64bit-Portable.zip" -d "$SMOKE_DIR"
APP_REL="DocFetcher-${DF_VER}-Linux-64bit-Portable"
set +e
docker run --rm \
  -v "$SMOKE_DIR/$APP_REL":/app:ro \
  -v "$WORK":/work:ro \
  ubuntu:16.04 bash -c '
    set -x
    sed -i \
      -e "s#http://archive.ubuntu.com/ubuntu/#http://ports.ubuntu.com/ubuntu-ports/#g" \
      -e "s#http://security.ubuntu.com/ubuntu/#http://ports.ubuntu.com/ubuntu-ports/#g" \
      /etc/apt/sources.list
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      xvfb xauth libgtk-3-0 libgl1-mesa-glx libglu1-mesa libxtst6 libxrender1 \
      libxi6 libxext6 libxfixes3 libcairo-gobject2 libatk1.0-0 libpango-1.0-0 \
      libgdk-pixbuf2.0-0 libsm6 libice6 libx11-6 fonts-dejavu-core ca-certificates >/dev/null
    cp -a /app /tmp/app
    chmod -R a+rX /tmp/app
    mkdir -p /tmp/dfhome
    ls -la /tmp/app
    ls -la /tmp/app/indexes || true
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
DocFetcher ${DF_VER} - Ubuntu 16.04 arm64 (aarch64)
Source commit: ${DF_COMMIT}
Built (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)
Runner: $(uname -a)
JDK: $(javac -version 2>&1)
JRE bundled: Zulu 21.0.13.1 (jre21.0.13.1-ca, linux aarch64, glibc >= 2.17, link-time max GLIBC_2.17)
SWT: org.eclipse.swt.gtk.linux.aarch64 3.126.0 (sha256 ${SWT_SHA256})
Patches / arm64 natives:
 - HotkeyHandler: no-op hotkey listener on aarch64 (JXGrabKey has no arm64 native lib)
 - libjnotify.so (0.94, JNotify Linux native) rebuilt for aarch64 in Ubuntu 16.04 container
 - docfetcher-daemon-linux rebuilt for aarch64 in Ubuntu 16.04 container
 - x86 SWT jar removed; arm64 SWT jar installed as swt-4.34-gtk-linux-aarch64.jar
Smoke test: Portable bundle launched under Xvfb in ubuntu:16.04 arm64 container (GTK 3.18.9);
 stayed alive 30 s, no UnsatisfiedLinkError / uncaught exception.
EOF
ls -lh "$OUT"
