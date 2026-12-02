"""Does the runtime code at an address match our compiled artifact?

usage: verify_code.py <artifact.json> <onchain-code-hex, or - to read it from stdin> [library-address]
Compares byte for byte, except the immutable slots (filled by the constructor; their values are checked
separately through getters) and library link slots (replaced with the given library address).
Exit 0 on a match, 1 otherwise.
"""
import json
import sys

art = json.load(open(sys.argv[1], encoding='utf-8'))['deployedBytecode']
got = (sys.stdin.read() if sys.argv[2] == '-' else sys.argv[2]).strip().lower().removeprefix('0x')
lib = sys.argv[3].lower().removeprefix('0x') if len(sys.argv) > 3 else None

want = art['object'].lower().removeprefix('0x')
for _file, libs in (art.get('linkReferences') or {}).items():
    for _name, refs in libs.items():
        if lib is None:
            print('artifact links a library but none was given')
            sys.exit(1)
        for r in refs:
            s = r['start'] * 2
            want = want[:s] + lib + want[s + 40:]

if len(want) != len(got):
    print(f'length differs: compiled {len(want) // 2} bytes, on chain {len(got) // 2} bytes')
    sys.exit(1)

w, g = bytearray.fromhex(want), bytearray.fromhex(got)
# the trailing CBOR metadata (source hash, compiler version) is not code. Its length is read from OUR artifact only
# (never from the code under test, which could claim its own body is metadata) and the same span is ignored in both.
n = int.from_bytes(w[-2:], 'big') + 2
if not 2 < n < len(w) or w[-n] & 0xe0 != 0xa0:  # CBOR map header: the metadata section must start with one
    print('artifact has no recognisable metadata section')
    sys.exit(1)
w[-n:] = bytes(n)
g[-n:] = bytes(n)
for refs in (art.get('immutableReferences') or {}).values():
    for r in refs:
        w[r['start']:r['start'] + r['length']] = bytes(r['length'])
        g[r['start']:r['start'] + r['length']] = bytes(r['length'])
if w != g:
    first = next(i for i in range(len(w)) if w[i] != g[i])
    print(f'code differs from the compiled artifact at byte {first}')
    sys.exit(1)
