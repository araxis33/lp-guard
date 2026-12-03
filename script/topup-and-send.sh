#!/usr/bin/env bash
# One run, two transfers from the deploy wallet (key read from .env.live, never printed or put on a command line):
#   1. 0.0002 ETH into the v2 guard's check reserve (GuardFactory.fundChecks), so the hourly checks and the
#      daily review keep running;
#   2. 0.0002 ETH to the owner's wallet for door 2 (depositFor).
# Refuses to run if the deploy wallet would fall below 0.0008 ETH (kept for the Shield's callback reserve).
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . ./.env.live; set +a
export PATH="/c/Users/User/tools/foundry:$PATH"
R=https://mainnet.base.org
FACTORY=0x0d24Dfab63977d0604548F49f8B2Ff7e9C49D72e
GUARD=0xBefdE9fA8A841897e66F5DA8E87698D787fD0953
OWNER=0x2ab08a231389fD6c1cb368769aE5Ba3f999209e4
AMT=200000000000000      # 0.0002 ETH in wei
KEEP=800000000000000     # 0.0008 ETH stays for the Shield

bal=$(cast balance "$LIVE_ADDRESS" --rpc-url $R)
python -I -c "import sys; b,a,k=map(int,sys.argv[1:]); sys.exit(0 if b-2*a-30000000000000>=k else 1)" "$bal" $AMT $KEEP \
  || { echo "deploy wallet has $(cast from-wei "$bal") ETH: not enough to send 0.0004 and keep 0.0008"; exit 1; }

echo "1/2 top up the guard's check reserve with 0.0002 ETH..."
python -I script/send.py $R $FACTORY $AMT "$(cast calldata "fundChecks(address,(uint32,uint256,uint256,bytes,uint256))" $GUARD "(3600,$AMT,0,0x,0)")"
echo "2/2 send 0.0002 ETH to the owner's wallet..."
python -I script/send.py $R $OWNER $AMT 0x

echo "guard reserve: $(cast balance $GUARD --ether --rpc-url $R) ETH"
echo "owner wallet:  $(cast balance $OWNER --ether --rpc-url $R) ETH"
echo "deploy wallet: $(cast balance "$LIVE_ADDRESS" --ether --rpc-url $R) ETH"
