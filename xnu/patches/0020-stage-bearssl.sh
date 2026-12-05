#!/bin/bash
# Pinned, portable constant-time AES for the SWEET legacy CBC/ECB API.
set -euo pipefail
[[ "${MACHINE_CONFIG:-}" == SWEET ]] || exit 0
[[ -f libkern/crypto/corecrypto_aes.c ]] || exit 1
bearssl_sha=7bea48e5e850ab4cafbe68d3765cdaba13a86d6f
bearssl_tmp=$(mktemp -d)
trap 'rm -rf "$bearssl_tmp"' EXIT
# The repo's copy first (xnu/third_party/bearssl: www.bearssl.org refused GitHub's macOS runners with
# HTTP 502, 2026-12-05): $BEARSSL_DIR, or the checkout's in CI; its COMMIT must be the pin.
bearssl_dir=${BEARSSL_DIR:-${GITHUB_WORKSPACE:+$GITHUB_WORKSPACE/xnu/third_party/bearssl}}
if [[ -n "$bearssl_dir" && -f "$bearssl_dir/COMMIT" && "$(cat "$bearssl_dir/COMMIT")" == "$bearssl_sha" ]]; then
    cp -R "$bearssl_dir/." "$bearssl_tmp/"
    echo "BearSSL $bearssl_sha from $bearssl_dir"
else
    git init -q "$bearssl_tmp"
    for try in 1 2 3 4 5 6; do
        git -C "$bearssl_tmp" fetch -q --depth 1 \
            https://www.bearssl.org/git/BearSSL "$bearssl_sha" && break
        [[ $try == 6 ]] && { echo "BearSSL fetch failed 6 times" >&2; exit 1; }
        echo "BearSSL fetch attempt $try failed; retrying in $((try * 20)) s" >&2
        sleep $((try * 20))
    done
    git -C "$bearssl_tmp" checkout -q FETCH_HEAD
    [[ "$(git -C "$bearssl_tmp" rev-parse HEAD)" == "$bearssl_sha" ]]
fi
python3 - "$bearssl_tmp" <<'PY'
from pathlib import Path
import shutil
import sys

source = Path(sys.argv[1])
target = Path('libkern/crypto/sweet_bearssl')
if target.exists():
    raise SystemExit(f'refusing to overwrite existing AES source: {target}')
shutil.copytree(source / 'inc', target / 'inc')
(target / 'src/symcipher').mkdir(parents=True)
for file in ('inner.h', 'config.h'):
    shutil.copy2(source / 'src' / file, target / 'src' / file)
# XNU exports machine/limits.h instead of the userspace limits.h.
header = target / 'src/inner.h'
text = header.read_text()
assert text.count('#include <limits.h>') == 1
header.write_text(text.replace('#include <limits.h>',
    '#if defined(KERNEL)\n#include <machine/limits.h>\n'
    '#else\n#include <limits.h>\n#endif'))
for name in ('aes_ct', 'aes_ct_enc', 'aes_ct_dec', 'aes_ct_cbcenc', 'aes_ct_cbcdec'):
    shutil.copy2(source / 'src/symcipher' / (name + '.c'),
                 target / 'src/symcipher' / (name + '.c'))
# MD5, SHA-1 and SHA-384/512 for the legacy hash APIs, with their codecs.
for name in ('hash/md5.c', 'codec/dec32le.c', 'codec/enc32le.c',
             'hash/sha1.c', 'codec/dec32be.c', 'codec/enc32be.c',
             'hash/sha2big.c', 'codec/dec64be.c', 'codec/enc64be.c'):
    (target / 'src' / name).parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source / 'src' / name, target / 'src' / name)
shutil.copy2(source / 'LICENSE.txt', target / 'LICENSE.txt')
PY
echo "Staged BearSSL portable AES, MD5, SHA-1 and SHA-384/512 ($bearssl_sha) for SWEET"
