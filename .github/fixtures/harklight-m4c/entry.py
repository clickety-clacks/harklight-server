"""Detached root entrypoint. This file has not been executed or installed."""
import importlib
import os
from pathlib import Path
import stat
import sys


def main():
    if not sys.flags.isolated or not sys.dont_write_bytecode:
        raise RuntimeError('isolated_no_bytecode_entry_required')
    root = Path('/opt/harklight-m4c-reviewed')
    if os.geteuid() != 0 or Path(__file__).absolute() != root / 'entry.py':
        raise RuntimeError('uninstalled_review_source')
    # -I excludes cwd/environment import paths. Add only this fixed root-owned
    # source directory after ancestry/source checks. Exact content authentication
    # is an additional approval.job_context dependency, not implied by root uid.
    for path in (Path('/'), Path('/opt'), root):
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise RuntimeError('trusted_source_directory_required')
    for path in root.iterdir():
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise RuntimeError('trusted_source_file_required')
    if len(sys.argv) != 2 or sys.argv[1] not in ('stage', 'observe', 'teardown'):
        raise RuntimeError('unsupported_entry')
    sys.path.insert(0, str(root))
    return importlib.import_module(sys.argv[1]).main()


if __name__ == '__main__':
    sys.exit(main())
