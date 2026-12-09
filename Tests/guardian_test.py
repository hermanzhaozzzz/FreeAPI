"""Test guardian cleanup and port takeover with disposable local processes."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

guardian_script = Path(__file__).resolve().parents[1] / 'Resources/guardian.sh'
port_helper = guardian_script.parents[1] / 'build/tests/FreeAPI'

def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False

for force_quit in (False, True):
    owner = subprocess.Popen(['sleep', '300'])
    guardian = subprocess.Popen([
        '/bin/sh', str(guardian_script), str(owner.pid), sys.executable, '-u', '-c',
        'import os,time; print(os.getpid(), flush=True); time.sleep(300)'
    ], stdout=subprocess.PIPE, text=True)
    worker_pid = None
    try:
        worker_pid = int(guardian.stdout.readline())
        if force_quit:
            owner.kill()
            owner.wait(timeout=2)
        else:
            guardian.terminate()
        guardian.wait(timeout=8)
        deadline = time.monotonic() + 2
        while alive(worker_pid) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert not alive(worker_pid), 'Guardian left its worker running'
    finally:
        for process in (guardian, owner):
            if process.poll() is None:
                process.kill()
            process.wait(timeout=3)
        if worker_pid and alive(worker_pid):
            os.kill(worker_pid, 9)
print('PASS guardian cleanup on normal exit and owner force-quit')

listener_code = '''
import signal, socket, sys, time
if sys.argv[1] == 'ignore':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
family = socket.AF_INET6 if sys.argv[1] == 'ipv6' else socket.AF_INET
with socket.socket(family, socket.SOCK_STREAM) as listener:
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if family == socket.AF_INET6:
        listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    listener.bind(('::1' if family == socket.AF_INET6 else '127.0.0.1', int(sys.argv[2])))
    listener.listen()
    print(listener.getsockname()[1], flush=True)
    if sys.argv[1] != 'replacement':
        time.sleep(300)
'''

for mode, expected_signal in [('default', signal.SIGTERM), ('ignore', signal.SIGKILL)]:
    holder = subprocess.Popen(
        [sys.executable, '-c', listener_code, mode, '0'],
        stdout=subprocess.PIPE, text=True,
    )
    client = None
    other_listener = None
    try:
        port = str(int(holder.stdout.readline()))
        other_listener = subprocess.Popen(
            [sys.executable, '-c', listener_code, 'ipv6', port],
            stdout=subprocess.PIPE, text=True,
        )
        assert other_listener.stdout.readline().strip() == port
        client = subprocess.Popen([
            sys.executable, '-c',
            'import socket,sys,time; s=socket.create_connection(("127.0.0.1",int(sys.argv[1])),3); '
            'print("connected",flush=True); time.sleep(300)', port,
        ], stdout=subprocess.PIPE, text=True)
        assert client.stdout.readline().strip() == 'connected'
        result = subprocess.run([
            '/bin/sh', str(guardian_script), str(os.getpid()), '--claim-port', port, str(port_helper),
            sys.executable, '-c', listener_code, 'replacement', port,
        ], capture_output=True, text=True, timeout=12)
        assert result.returncode == 0, result.stderr
        assert port in result.stdout.splitlines(), 'Replacement failed to listen on the original port'
        assert holder.wait(timeout=2) == -expected_signal, 'Listener received an unexpected signal'
        assert client.poll() is None, 'Guardian terminated a client of the occupied port'
        assert other_listener.poll() is None, 'Guardian terminated an unrelated IPv6 listener'
    finally:
        for process in (other_listener, client, holder):
            if process is not None:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=3)
print('PASS guardian reclaims the IPv4 listener and leaves the client and IPv6 listener running')
