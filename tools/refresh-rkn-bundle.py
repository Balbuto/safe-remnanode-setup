#!/usr/bin/env python3
"""Check/refresh the vendored RKN Watcher from its pinned upstream plus local safety patches."""
import argparse
import hashlib
import pathlib
import re
import subprocess
import sys

sys.dont_write_bytecode = True
from build_standalone import RKN_EXECUTABLES, VENDOR, VENDOR_FILES, manifest_bytes

REVISION = '3c88c27a65181a93921a21b2d8a28f2292df1e03'
PATCH_FILE = pathlib.Path(__file__).with_name('rkn-watcher-downstream.patch')
ADAPTATIONS = {
    'lib/config.sh': (
        b'SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"',
        b'SCRIPT_DIR="$RKN_ROOT"',
    ),
    'installer.sh': (
        b'    ensure_nftables y || { error "',
        b'    ensure_nftables n || { error "',
    ),
}


def apply_unified_patch(files, patch_path):
    """Apply the checked-in, context-bearing local patch without external `patch`."""
    patch = patch_path.read_text(encoding='utf-8').splitlines(keepends=True)
    index = 0
    changed = set()
    hunk_header = re.compile(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@')
    while index < len(patch):
        header = patch[index]
        if not header.startswith('--- a/'):
            index += 1
            continue
        name = header[len('--- a/'):].strip().split('\t', 1)[0]
        if name not in files:
            raise SystemExit(f'local patch references unpinned file: {name}')
        if index + 1 >= len(patch) or not patch[index + 1].startswith('+++ b/'):
            raise SystemExit(f'malformed local patch header: {name}')
        source = files[name].decode('utf-8').splitlines(keepends=True)
        cursor = 0
        index += 2
        while index < len(patch) and not patch[index].startswith('--- a/'):
            if not patch[index].startswith('@@ '):
                index += 1
                continue
            match = hunk_header.match(patch[index])
            if not match:
                raise SystemExit(f'malformed patch hunk for {name}: {patch[index].rstrip()}')
            old_start = int(match.group(1))
            index += 1
            old_lines, new_lines = [], []
            while index < len(patch):
                line = patch[index]
                if line.startswith('@@ ') or line.startswith('--- a/'):
                    break
                if line.startswith('\\'):
                    index += 1
                    continue
                marker, content = line[:1], line[1:]
                if marker == ' ':
                    old_lines.append(content)
                    new_lines.append(content)
                elif marker == '-':
                    old_lines.append(content)
                elif marker == '+':
                    new_lines.append(content)
                else:
                    break
                index += 1
            if old_lines:
                position = next((pos for pos in range(cursor, len(source) - len(old_lines) + 1)
                                 if source[pos:pos + len(old_lines)] == old_lines), None)
                if position is None:
                    raise SystemExit(f'local patch context mismatch: {name}, near line {old_start}')
            else:
                position = max(0, old_start - 1)
            source[position:position + len(old_lines)] = new_lines
            cursor = position + len(new_lines)
        files[name] = ''.join(source).encode('utf-8')
        changed.add(name)
    if not changed:
        raise SystemExit(f'local patch is empty or unreadable: {patch_path}')
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('upstream_clone', type=pathlib.Path)
    parser.add_argument('--check', action='store_true',
                        help='compare vendor/ with pinned upstream, adaptations, and local safety patch')
    args = parser.parse_args()

    def git_file(name):
        return subprocess.check_output(['git', '-C', str(args.upstream_clone), 'show', f'{REVISION}:{name}'])

    checksums = dict(line.split()[::-1] for line in git_file('SHA256SUMS').decode('utf-8').splitlines() if line.strip())
    files = {name: git_file(name) for name in VENDOR_FILES if name != 'UPSTREAM_COMMIT'}
    for name, data in files.items():
        if hashlib.sha256(data).hexdigest() != checksums.get(name):
            raise SystemExit(f'upstream SHA256SUMS mismatch: {name}')
    for name, (old, new) in ADAPTATIONS.items():
        if files[name].count(old) != 1:
            raise SystemExit(f'expected adaptation not found exactly once: {name}')
        files[name] = files[name].replace(old, new, 1)
    if not PATCH_FILE.is_file():
        raise SystemExit(f'missing downstream patch: {PATCH_FILE}')
    apply_unified_patch(files, PATCH_FILE)
    files['UPSTREAM_COMMIT'] = (REVISION + '\n').encode('ascii')
    files['SHA256SUMS'] = manifest_bytes(files)
    for name, data in files.items():
        afile = VENDOR / name
        if args.check:
            if not afile.is_file() or afile.read_bytes() != data:
                raise SystemExit(f'different pinned vendor file: {name}')
        else:
            afile.parent.mkdir(exist_ok=True, parents=True)
            afile.write_bytes(data)
            afile.chmod(0o755 if name in RKN_EXECUTABLES else 0o644)
    version = files['VERSION'].decode('ascii').strip()
    print(f'RKN Watcher {version} (upstream {REVISION} + local patch): {len(files)} vendor files')


if __name__ == '__main__':
    main()
