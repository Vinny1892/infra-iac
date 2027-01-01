"""Aloca N MiB anonimos, toca cada pagina, segura S segundos e sai 0. Uso: hog.py N S"""
import sys
import time

n = int(sys.argv[1])
hold = float(sys.argv[2]) if len(sys.argv) > 2 else 5
chunks = []
for i in range(n):
    b = bytearray(1024 * 1024)
    for j in range(0, len(b), 4096):
        b[j] = 1
    chunks.append(b)
print(f'allocated {n} MiB', flush=True)
time.sleep(hold)
# releitura: forca swap-in das paginas que foram para o swap
s = 0
for b in chunks:
    for j in range(0, len(b), 4096):
        s += b[j]
print(f'touched {s} pages ok', flush=True)
