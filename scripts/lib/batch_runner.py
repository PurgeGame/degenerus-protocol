"""Child-process and file helpers shared by the Foundry and Hardhat batch runners."""

import json
import os
from pathlib import Path
import signal
import subprocess
import time


def wait_for_process_group_exit(group):
    """On Linux, wait for killed compiler descendants before restoring their inputs."""
    proc = Path('/proc')
    if not proc.is_dir():
        return  # Other Unix platforms still receive the process-group SIGKILL.
    while True:
        live = False
        for entry in proc.iterdir():
            if not entry.name.isdigit():
                continue
            try:
                fields = (entry / 'stat').read_text().rsplit(')', 1)[1].split()
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                continue
            if int(fields[2]) == group and fields[0] not in ('Z', 'X'):
                live = True
                break
        if not live:
            return
        time.sleep(0.02)


def write_json(path, data):
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(data, indent=2) + "\n")
    temporary.replace(path)


def captured_files(folder):
    """Follow dependency-directory links, retaining aliases and stopping cycles."""
    pending = [(Path(folder), frozenset())]
    while pending:
        path, ancestors = pending.pop()
        if path.is_dir():
            target = path.resolve()
            if target not in ancestors:
                parents = ancestors | {target}
                pending.extend((child, parents) for child in path.iterdir())
        elif path.is_file():
            yield path


def run_child(command, **kwargs):
    child = subprocess.Popen(command, start_new_session=True, **kwargs)
    try:
        code = child.wait()
        # Even a successful wrapper may leave a compiler reading patched inputs.
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        wait_for_process_group_exit(child.pid)
        return code
    except BaseException:
        # Stop Forge and solc before restoring their compile inputs. Ignore
        # repeated interrupts while completing cleanup.
        handlers = {sig: signal.signal(sig, signal.SIG_IGN)
                    for sig in (signal.SIGTERM, signal.SIGINT)}
        try:
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
            # A wrapper can exit while solc ignores SIGTERM. Parent exit
            # alone does not establish that all compile-input readers stopped.
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            wait_for_process_group_exit(child.pid)
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)
        raise
