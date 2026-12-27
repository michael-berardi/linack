"""Check real TTY input and SIGWINCH through either CLI, including hijack."""
import fcntl
import os
import pty
import select
import signal
import struct
import sys
import termios
import time


def check(args):
    pid, fd = pty.fork()
    if not pid:
        os.execvp(args[0], args)
    seen = b''
    try:
        for rows, cols in [(34, 87), (41, 104)]:
            end = time.monotonic() + 8
            size = struct.pack('HHHH', rows, cols, 0, 0)
            expect = ('size:%d %d' % (rows, cols)).encode()
            while expect not in seen:
                if time.monotonic() > end:
                    raise RuntimeError((args, seen))
                fcntl.ioctl(fd, termios.TIOCSWINSZ, size)
                os.kill(pid, signal.SIGWINCH)
                time.sleep(0.15)
                os.write(fd, b'echo size:$(stty size)\n')
                if select.select([fd], [], [], .3)[0]:
                    seen += os.read(fd, 4096)
        time.sleep(.25)
        os.write(fd, b'exit\n')
        for _ in range(80):
            done, status = os.waitpid(pid, os.WNOHANG)
            if done:
                pid = 0
                if status:
                    raise RuntimeError((args, seen, status))
                return
            if select.select([fd], [], [], .05)[0]:
                try:
                    seen += os.read(fd, 4096)
                except OSError:
                    time.sleep(.05)
        raise RuntimeError('terminal did not exit: %r' % seen)
    finally:
        if pid:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        os.close(fd)


check([sys.argv[1], 'exec', '-it', sys.argv[2], 'sh'])
check([sys.argv[1], 'attach', sys.argv[2]])
