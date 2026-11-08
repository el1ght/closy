#!/usr/bin/env python3
"""Checks the interface translations: every L("…") key in Sources/Closy has a Ukrainian and an
English entry in Localization.swift, and the table has no leftover keys.
Usage: scripts/check-l10n.py   (exit code 1 when something is missing)"""
import glob, os, re, sys

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
keys = []
for path in sorted(glob.glob('Sources/Closy/*.swift')):
    if path.endswith('Localization.swift'):
        continue
    for m in re.finditer(r'\bL\("((?:[^"\\\n]|\\.)*)"', open(path, encoding='utf-8').read()):
        if m.group(1) not in keys:
            keys.append(m.group(1))
table = open('Sources/Closy/Localization.swift', encoding='utf-8').read()
have = set(re.findall(r'^\s*"((?:[^"\\\n]|\\.)*)":\s*\(', table, re.M))
missing = [k for k in keys if k not in have]
unused = sorted(k for k in have if k not in keys)
print(f'keys {len(keys)}, missing {len(missing)}, unused {len(unused)}')
for k in missing:
    print('missing:', k)
for k in unused:
    print('unused: ', k)
sys.exit(1 if missing else 0)
