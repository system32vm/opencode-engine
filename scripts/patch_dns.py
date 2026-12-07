"""Repoint a musl loader's hardcoded DNS paths at relative etc/ ones.

Shorter replacements only: the padded remainder is NULs, so segment sizes
never move. Mirrors EngineDnsPatch in the Android app, extended with the
stock Alpine paths (/etc/...). Returns how many paths were repointed.
"""
import pathlib

REPLACEMENTS = [
    (b"/data/data/com.termux/files/usr/etc/resolv.conf", b"etc/resolv.conf"),
    (b"/data/data/com.termux/files/usr/etc/hosts", b"etc/hosts"),
    (b"/etc/resolv.conf", b"etc/resolv.conf"),
    (b"/etc/hosts", b"etc/hosts"),
]


def patch(loader: pathlib.Path) -> int:
    out = bytearray(loader.read_bytes())
    count = 0
    for old, new in REPLACEMENTS:
        idx = out.find(old)
        if idx < 0:
            continue
        out[idx:idx + len(new)] = new
        for i in range(idx + len(new), idx + len(old)):
            out[i] = 0
        count += 1
    if count:
        loader.write_bytes(bytes(out))
    return count


if __name__ == "__main__":
    import sys
    print(patch(pathlib.Path(sys.argv[1])))
