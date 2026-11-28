#!/usr/bin/env python3
# Linux model of FreeBSD lockf(1) (releng/15.0 usr.bin/lockf/lockf.c):
#  command mode: lock held ONLY by lockf; child closes lockfd before exec;
#                SIGINT/SIGQUIT ignored, SIGTERM -> cleanup and die.
#  fd mode (numeric arg, no command): flock(fd, LOCK_EX|LOCK_NB) retried until
#                -t expires; exit 0 (lock stays on the open file description).
import fcntl, os, signal, sys, time
args = sys.argv[1:]; waitsec = None
while args and args[0].startswith('-') and args[0] != '-':
    a = args.pop(0)
    if a == '-t': waitsec = int(args.pop(0))
    elif a.startswith('-t'): waitsec = int(a[2:])
    else:
        for c in a[1:]:
            if c not in 'knsTpw': sys.exit(64)
if not args: sys.exit(64)
name = args.pop(0)
def lock(fd):
    deadline = None if waitsec is None else time.time() + waitsec
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); return True
        except BlockingIOError:
            if waitsec == 0 or (deadline is not None and time.time() >= deadline): return False
            time.sleep(0.01)
if not args and not name.startswith('/'):
    sys.exit(0 if lock(int(name)) else 75)
fd = os.open(name, os.O_RDONLY | os.O_CREAT, 0o666)
if not lock(fd): sys.exit(75)
signal.signal(signal.SIGINT, signal.SIG_IGN); signal.signal(signal.SIGQUIT, signal.SIG_IGN)
pid = os.fork()
if pid == 0:
    os.close(fd)
    signal.signal(signal.SIGINT, signal.SIG_DFL); signal.signal(signal.SIGQUIT, signal.SIG_DFL)
    os.execvp(args[0], args)
def killed(sig, frm):
    signal.signal(sig, signal.SIG_DFL); os.kill(os.getpid(), sig)
signal.signal(signal.SIGTERM, killed)
_, st = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(st) & 0xff)
