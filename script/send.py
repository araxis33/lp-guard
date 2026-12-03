"""Send one transaction from the deploy wallet: key from the LIVE_PRIVATE_KEY environment variable (never on a
command line), signed locally, sent raw, waits for the receipt.

usage: send.py <rpc> <to> <value-wei> <data-hex>
prints: the transaction hash and its status (1 = success); exit 1 on a revert or a refused send
"""
import json
import os
import sys
import time
import urllib.request

from eth_account import Account


def rpc(url, method, params):
    req = urllib.request.Request(url, json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}).encode(),
                                 {'Content-Type': 'application/json', 'User-Agent': 'lp-guard-send'})
    with urllib.request.urlopen(req, timeout=60) as r:
        d = json.loads(r.read())
    if 'error' in d:
        sys.exit(f"{method}: {d['error'].get('message')}")
    return d['result']


url, to, value, data = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
acct = Account.from_key(os.environ['LIVE_PRIVATE_KEY'])
call = {'from': acct.address, 'to': to, 'value': hex(value), 'data': data}
gas = int(int(rpc(url, 'eth_estimateGas', [call]), 16) * 13 // 10)  # a refusal here stops before anything is signed
base = int(rpc(url, 'eth_getBlockByNumber', ['latest', False])['baseFeePerGas'], 16)
tip = 1_000_000  # 0.001 gwei
tx = {'chainId': int(rpc(url, 'eth_chainId', []), 16), 'nonce': int(rpc(url, 'eth_getTransactionCount', [acct.address, 'pending']), 16),
      'to': to, 'value': value, 'data': data, 'gas': gas, 'maxFeePerGas': base * 2 + tip, 'maxPriorityFeePerGas': tip}
signed = Account.sign_transaction(tx, acct.key)
h = rpc(url, 'eth_sendRawTransaction', ['0x' + signed.raw_transaction.hex().removeprefix('0x')])
for _ in range(60):
    rc = rpc(url, 'eth_getTransactionReceipt', [h])
    if rc:
        print(h, 'status', int(rc['status'], 16))
        sys.exit(0 if int(rc['status'], 16) == 1 else 1)
    time.sleep(2)
sys.exit(f'{h}: no receipt after 2 minutes, check it on basescan')
