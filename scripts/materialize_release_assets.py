#!/usr/bin/env python3
"""Recover once from a timed-out GitHub attestation check before signing."""
from pathlib import Path
import runpy
import subprocess
import sys


MATERIALIZER = Path(__file__).resolve().parent / 'release/materialize-runtime-assets.py'


def main():
    try:
        runpy.run_path(str(MATERIALIZER), run_name='__main__')
    except subprocess.TimeoutExpired as error:
        if not isinstance(error.cmd, list) or error.cmd[:3] != ['gh', 'attestation', 'verify']:
            raise
    else:
        return

    # Recheck every subject with the original inputs. Never resume a partial verdict.
    print('Attestation timed out. Refreshing GitHub trust metadata before one full verification.',
          file=sys.stderr)
    subprocess.run(['gh', 'attestation', 'trusted-root', '--verify-only'], check=True, timeout=120)
    runpy.run_path(str(MATERIALIZER), run_name='__main__')


if __name__ == '__main__':
    main()
