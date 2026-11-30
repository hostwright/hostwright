#!/usr/bin/env python3
"""Read the current release line from HostwrightIdentity.releaseTarget, the one release authority."""
import argparse
import pathlib
import re

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
IDENTITY = 'Sources/HostwrightCore/HostwrightIdentity.swift'
LINE = r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'
VERSION = re.compile(r'(' + LINE + r')(?:-(dev|rc)\.([1-9][0-9]*))?')
CHANNEL_LIMITS = {'dev': 999, 'rc': 99}


def shape(value):
    """Return (line, channel) for a release version; channel is stable, dev or rc."""
    match = VERSION.fullmatch(value) if isinstance(value, str) else None
    if not match or (match[2] and int(match[3]) > CHANNEL_LIMITS[match[2]]):
        raise ValueError('release version must be X.Y.Z, X.Y.Z-dev.1..999, or X.Y.Z-rc.1..99')
    return match[1], match[2] or 'stable'


def is_stable(value):
    return shape(value)[1] == 'stable'


def identity_text(root=None):
    return (pathlib.Path(root or REPO_ROOT) / IDENTITY).read_text(encoding='utf-8')


def target(root=None, text=None):
    source = identity_text(root) if text is None else text
    match = re.search(r'releaseTarget = "v(' + LINE + r')"', source)
    if match is None:
        raise ValueError(f'{IDENTITY} has no releaseTarget of the form vX.Y.Z')
    return 'v' + match[1]


def require_current(value, root=None):
    line = shape(value)[0]
    current = target(root)
    if 'v' + line != current:
        raise ValueError(f'release version {value} is not on the current release line {current}')
    return value


def contracts_dir(root=None):
    return pathlib.Path(root or REPO_ROOT) / 'contracts' / target(root)


def roadmap_dir(root=None):
    return pathlib.Path(root or REPO_ROOT) / 'docs' / 'roadmap' / target(root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('field', choices=['target', 'contracts-dir'])
    parser.add_argument('--root', type=pathlib.Path, default=REPO_ROOT)
    args = parser.parse_args()
    if args.field == 'target':
        print(target(args.root))
    else:
        print(contracts_dir(args.root).relative_to(args.root).as_posix())


if __name__ == '__main__':
    main()
