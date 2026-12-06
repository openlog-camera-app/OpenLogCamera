import sys
from luts_core import *
N = int(sys.argv[1]) if len(sys.argv) > 1 else 33
for name, (fn, title) in LUTS.items():
    write_cube(f"../Resources/LUTs/{name}.cube", title, N, build(fn, N))
    print("wrote", name, N)
