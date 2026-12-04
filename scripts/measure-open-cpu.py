#!/usr/bin/env python3
"""Замер CPU установленного Processes при открытом меню."""

import argparse
import os
import re
import subprocess
import time


BINARY = "/Applications/Processes.app/Contents/MacOS/ProcessesMenu"


def snapshot(pid):
    result = subprocess.run(
        ["ps", "-p", pid, "-o", "lstart=,time=,comm="],
        capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"},
    )
    if result.returncode or not result.stdout.strip():
        raise SystemExit("Процесс завершился. Запусти Processes и повтори замер.")
    # BSD ps prints five words for lstart, then CPU time and the executable.
    *started, cpu, path = result.stdout.split()
    if path != BINARY:
        raise SystemExit("PID теперь принадлежит другому процессу. Повтори замер.")
    seconds = 0.0
    for part in cpu.split(":"):
        seconds = seconds * 60 + float(part)
    return started, seconds


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--delay", type=int, default=10, help="секунд на открытие меню (10)")
    parser.add_argument("--duration", type=int, default=120, help="длительность замера в секундах (120)")
    args = parser.parse_args()
    if args.delay < 0 or args.duration <= 0:
        parser.error("--delay должен быть ≥ 0, --duration должен быть > 0")

    result = subprocess.run(["pgrep", "-fx", re.escape(BINARY)], capture_output=True, text=True)
    pids = result.stdout.split()
    if len(pids) != 1:
        raise SystemExit(f"Ожидается один запущенный экземпляр {BINARY}. Найдено: {len(pids)}.")
    pid = pids[0]
    print(f"Открой Processes → «Все процессы». До начала замера {args.delay} с.", flush=True)
    time.sleep(args.delay)
    print(f"Идёт замер ({args.duration} с). Оставь меню открытым.", flush=True)
    identity, before = snapshot(pid)
    start = time.monotonic()
    time.sleep(args.duration)
    current_identity, after = snapshot(pid)
    elapsed = time.monotonic() - start
    if current_identity != identity or after < before:
        raise SystemExit("Приложение перезапустилось. Повтори замер.")
    used = after - before
    print(f"Готово. Средний CPU: {100 * used / elapsed:.2f}% одного ядра "
          f"({used:.2f} с CPU за {elapsed:.1f} с). Меню можно закрыть.")


if __name__ == "__main__":
    main()
