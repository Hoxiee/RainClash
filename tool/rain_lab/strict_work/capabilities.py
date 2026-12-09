"""Run an isolated Helper lane with its production network capabilities."""

import ctypes
import os
import sys
from pathlib import Path

mapping = Path('/proc/self/uid_map').read_text().split()
if len(mapping) != 3 or mapping[0] != '0' or mapping[2] != '1':
    raise SystemExit('Capability checks require the isolated user/network namespace')

libc = ctypes.CDLL(None, use_errno=True)


def checked(result):
    if result:
        raise OSError(ctypes.get_errno(), 'Cannot configure isolated capabilities')


class Header(ctypes.Structure):
    _fields_ = [('version', ctypes.c_uint), ('pid', ctypes.c_int)]


class Capabilities(ctypes.Structure):
    _fields_ = [('effective', ctypes.c_uint), ('permitted', ctypes.c_uint),
                ('inheritable', ctypes.c_uint)]


for capability in range(int(Path('/proc/sys/kernel/cap_last_cap').read_text()) + 1):
    if capability not in (12, 13):
        checked(libc.prctl(24, capability, 0, 0, 0))
header = Header(0x20080522, 0)
capabilities = (Capabilities * 2)()
capabilities[0] = Capabilities(0x3000, 0x3000, 0x3000)
checked(libc.capset(ctypes.byref(header), ctypes.byref(capabilities)))
checked(libc.prctl(38, 1, 0, 0, 0))
for capability in (12, 13):
    checked(libc.prctl(47, 2, capability, 0, 0))
os.execv(sys.argv[1], sys.argv[1:])
