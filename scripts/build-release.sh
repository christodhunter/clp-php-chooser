#!/usr/bin/env bash
# Builds dist/clp-phpctl-<version>.tar.gz, its .sha256 and dist/install.sh (the installer pinned to that tarball) from the git-tracked files an end server needs.
# Owner root:root, modes 644/755, no macOS metadata; the same commit gives the same bytes.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
git rev-parse --git-dir >/dev/null 2>&1 || { echo "a git checkout is required" >&2; exit 1; }
# shellcheck disable=SC2016
python3 - <<'P'
import gzip, hashlib, io, os, subprocess, tarfile
ver = open('VERSION').read().strip()
import re
if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+([.+-][0-9A-Za-z.+-]+)?', ver):
    raise SystemExit('bad VERSION: %r' % ver)
paths = ['VERSION', 'LICENSE', 'README.md', 'CHANGELOG.md', 'docs', 'src', 'systemd', 'scripts/get-clp-phpctl.sh']
files = subprocess.check_output(['git', 'ls-files', '-z', '--'] + paths).decode().split('\0')
files = sorted(f for f in files if f)
for need in ('VERSION', 'LICENSE', 'src/install.sh', 'src/uninstall.sh', 'src/web/install-web.sh'):
    if need not in files:
        raise SystemExit('not tracked by git: ' + need)
mtime = int(os.environ.get('SOURCE_DATE_EPOCH') or subprocess.check_output(['git', 'log', '-1', '--format=%ct']).strip())
top = 'clp-phpctl-' + ver
def info(name, kind, mode, size=0):
    t = tarfile.TarInfo(name)
    t.type, t.mode, t.size, t.mtime = kind, mode, size, mtime
    t.uid = t.gid = 0
    t.uname = t.gname = 'root'
    return t
dirs = {top}
for f in files:
    d = os.path.dirname(f)
    while d:
        dirs.add(top + '/' + d)
        d = os.path.dirname(d)
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode='w', format=tarfile.USTAR_FORMAT) as tar:
    for d in sorted(dirs):
        tar.addfile(info(d, tarfile.DIRTYPE, 0o755))
    for f in files:
        if os.path.islink(f):
            raise SystemExit('symlink not allowed: ' + f)
        data = open(f, 'rb').read()
        mode = 0o755 if data.startswith(b'#!') else 0o644
        tar.addfile(info(top + '/' + f, tarfile.REGTYPE, mode, len(data)), io.BytesIO(data))
os.makedirs('dist', exist_ok=True)
out = 'dist/%s.tar.gz' % top
with open(out, 'wb') as fh, gzip.GzipFile(filename='', mode='wb', fileobj=fh, mtime=0) as gz:
    gz.write(buf.getvalue())
sha = hashlib.sha256(open(out, 'rb').read()).hexdigest()
with open(out + '.sha256', 'w') as fh:
    fh.write('%s  %s\n' % (sha, os.path.basename(out)))
print('%s (%d bytes, %d files)\nsha256 %s' % (out, os.path.getsize(out), len(files), sha))

# the release installer: not part of the tarball, because it carries the tarball's checksum
url = 'https://github.com/christodhunter/clp-php-chooser/releases/download/v%s/%s.tar.gz' % (ver, top)
script = open('scripts/get-clp-phpctl.sh').read()
for name, value in (('RELEASE_VERSION', ver), ('RELEASE_URL', url), ('RELEASE_SHA256', sha)):
    empty = '\n%s=""\n' % name
    if script.count(empty) != 1:
        raise SystemExit('scripts/get-clp-phpctl.sh: expected exactly one empty %s line' % name)
    script = script.replace(empty, '\n%s="%s"\n' % (name, value))
with open('dist/install.sh', 'w') as fh:
    fh.write(script)
os.chmod('dist/install.sh', 0o755)
print('dist/install.sh -> ' + url)
P
