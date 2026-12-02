"""Deploy transactions for live-v2.sh, without long command lines (Windows caps them near 32 KB, our creation code
is larger) and without the key on any command line: it is read from the LIVE_PRIVATE_KEY environment variable.

usage (the creation data or the signed transaction comes on stdin):
  tx.py est <rpc> <from> <value-wei>              -> gas for the creation, +30%; exit 1 if the node refuses (a dry run)
  tx.py sign <rpc> <nonce> <gas> <value-wei>      -> line 1: signed transaction, line 2: its hash
  tx.py publish <rpc>                             -> sends the signed transaction; "already known" and the like are fine
"""
import json
import os
import sys
import urllib.request

from eth_account import Account
from eth_utils import keccak


def rpc(url, method, params):
    req = urllib.request.Request(url, json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}).encode(),
                                 {'Content-Type': 'application/json', 'User-Agent': 'lp-guard-deploy'})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


def ok(url, method, params):
    d = rpc(url, method, params)
    if 'error' in d or d.get('result') is None:
        sys.exit(f'{method} refused')
    return d['result']


cmd, url = sys.argv[1], sys.argv[2]
body = sys.stdin.read().strip()
if cmd == 'est':
    d = rpc(url, 'eth_estimateGas', [{'from': sys.argv[3], 'value': hex(int(sys.argv[4])), 'data': body}])
    if 'error' in d or d.get('result') is None:
        sys.exit(1)
    print(int(d['result'], 16) * 13 // 10)
elif cmd == 'sign':
    chain = int(ok(url, 'eth_chainId', []), 16)
    price = int(ok(url, 'eth_gasPrice', []), 16) * 12 // 10  # legacy pricing: both chains take it; 20% over the quote
    tx = {'nonce': int(sys.argv[3]), 'gas': int(sys.argv[4]), 'value': int(sys.argv[5]), 'data': body,
          'gasPrice': price, 'chainId': chain}
    s = Account.sign_transaction(tx, os.environ['LIVE_PRIVATE_KEY'])
    raw = s.raw_transaction.hex()
    raw = raw if raw.startswith('0x') else '0x' + raw
    print(raw)
    print('0x' + keccak(hexstr=raw).hex().removeprefix('0x'))
elif cmd == 'publish':
    d = rpc(url, 'eth_sendRawTransaction', [body])
    m = str(d.get('error', {}).get('message', '')) if 'error' in d else ''
    # the same bytes sent again are fine; a nonce already used is settled by the receipt. Anything else is reported.
    if m and not any(k in m.lower() for k in ('already known', 'known transaction', 'already imported', 'nonce too low')):
        sys.exit('node refused the transaction: ' + m[:200])
else:
    sys.exit('unknown command')
