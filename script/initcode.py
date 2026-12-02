"""Creation code of a compiled contract, with its library linked, and its constructor's ABI signature.

usage: initcode.py <artifact.json> <library-address or ->
Prints two lines: the linked creation bytecode (0x...) and the constructor signature for `cast abi-encode`
(for example c(address,(address,uint256))). The deploy script appends the encoded arguments and signs that exact code.
"""
import json
import sys

a = json.load(open(sys.argv[1], encoding='utf-8'))
lib = None if sys.argv[2] == '-' else sys.argv[2].lower().removeprefix('0x')
code = a['bytecode']['object'].lower().removeprefix('0x')
for _file, libs in (a['bytecode'].get('linkReferences') or {}).items():
    for _name, refs in libs.items():
        if lib is None or len(lib) != 40:
            sys.exit('artifact links a library but no library address was given')
        for r in refs:
            s = r['start'] * 2
            code = code[:s] + lib + code[s + 40:]
if '__' in code:
    sys.exit('unlinked placeholder left in the creation code')


def t(p):
    if p['type'].startswith('tuple'):
        return '(' + ','.join(t(c) for c in p['components']) + ')' + p['type'][len('tuple'):]
    return p['type']


ctor = next((x for x in a['abi'] if x['type'] == 'constructor'), {'inputs': []})
print('0x' + code)
print('c(' + ','.join(t(p) for p in ctor['inputs']) + ')')
