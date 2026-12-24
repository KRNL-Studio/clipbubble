#!/usr/bin/env python3
"""Compares two runs of ./bench.sh --json: medians, and how many times faster the second one is."""
import json
import statistics
import sys

before, after = (json.load(open(p)) for p in sys.argv[1:3])
for name in before:
    if name not in after:
        continue
    a, b = statistics.median(before[name]), statistics.median(after[name])
    print(f"{name:<64}{a:>10.2f}{b:>10.2f}{a / b if b else float('inf'):>8.1f}×")
