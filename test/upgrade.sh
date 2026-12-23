#!/bin/bash
# Upgrades the LSP's CLN in place, the way a box does it (new image, same
# volume), and checks before and after that a wallet on its mixer can receive
# and pay, and that the node forwards. The mixer keeps running throughout.
#
#   test/upgrade.sh <old image> <new image>
set -euo pipefail
cd "$(dirname "$0")"

export OLD_IMAGE=$1 LSP_IMAGE=$1 LSP_PUBKEY=
NEW_IMAGE=$2
SEED=$(printf 'c7%.0s' {1..32}); export SEED # regtest only
export WALLET_TOKEN=regtest-only-token-0123456789

dc() { timeout 60 docker compose "$@" < /dev/null; }
cln() { local n=$1; shift; dc exec -T "$n" lightning-cli --network=regtest -N none "$@"; }
btc() { dc exec -T bitcoind bitcoin-cli -regtest -rpcuser=test -rpcpassword=test "$@"; }
mine() { btc generatetoaddress "$1" "$MINER" > /dev/null; }
wallet() { # method path [body]
  dc exec -T wallet node -e '
    const [method, path, body] = process.argv.slice(1);
    const headers = { authorization: "Bearer " + process.env.DAEMON_ADMIN_TOKEN, "content-type": "application/json" };
    fetch("http://127.0.0.1:8095" + path, { method, headers, body }).then(async (r) => console.log(await r.text()))' "$@"
}
# eventually <what> <seconds> <command...>: runs it until it succeeds
eventually() {
  local what=$1 end=$((SECONDS + $2)); shift 2
  until "$@" > /dev/null 2>&1; do
    if [ $SECONDS -ge $end ]; then echo "FAIL: $what"; return 1; fi
    sleep 1
  done
  echo "ok: $what"
}
is() { [ "$1" = "$2" ] || { echo "got '$1', want '$2'" >&2; return 1; }; }

finish() {
  local code=$?
  if [ $code -ne 0 ]; then
    dc ps -a
    for s in wallet mixer broker; do dc logs --no-log-prefix --tail 40 $s; done
    dc logs --no-log-prefix lsp | grep -E "BROKEN|UNUSUAL|plugin-manager|gateway" | tail -40
  fi
  dc down -v > /dev/null 2>&1
  exit $code
}
trap finish EXIT

funded() { cln "$1" listfunds | jq -e '.outputs | any(.status == "confirmed")'; }
channels() { is "$(cln lsp listpeerchannels | jq '[.channels[] | select(.state == "CHANNELD_NORMAL" and .peer_connected)] | length')" 2; }
mixer_listens() { grep -q "all subscriptions sent" <<< "$(dc logs mixer)"; }
connected() { wallet GET /health | jq -e .connected; }
settled() { is "$(wallet GET "/invoice/$1" | jq -r .state)" settled; }

forwards() { # alice pays bob through the LSP
  local inv; inv=$(cln bob invoice 1000sat "forward-$RANDOM$RANDOM" x | jq -r .bolt11)
  cln alice xpay "$inv" | jq -e .payment_preimage
}
receives() { # alice pays the wallet, which only the interceptor can deliver
  local r; r=$(wallet POST /invoice '{"sats":50000}')
  cln alice xpay "$(jq -r .invoice <<< "$r")" | jq -e .payment_preimage && settled "$(jq -r .payment_hash <<< "$r")"
}
pays() { # the wallet pays bob: mixer -> CLN's pay
  local inv; inv=$(cln bob invoice 21000sat "pay-$RANDOM$RANDOM" x | jq -r .bolt11)
  is "$(wallet POST /pay "{\"invoice\":\"$inv\"}" | jq -r .state)" settled
}
settings() {
  is "$(cln lsp askrene-listlayers xpay | jq -c '.layers[0] | [.disabled_nodes, [.channel_updates[].enabled]]')" "[[\"$ALICE\"],[false]]"
}
checks() { # || return: "set -e" is off while going back
  eventually "$1: both channels up" 60 channels || return 1
  eventually "$1: the wallet is online" 60 connected || return 1
  eventually "$1: the wallet receives" 60 receives || return 1
  eventually "$1: the wallet pays" 60 pays || return 1
  eventually "$1: forwards" 60 forwards || return 1
  eventually "$1: routing settings kept" 5 settings || return 1
}
version() { cln lsp getinfo | jq -r .version; }
start_lsp() { # image
  export LSP_IMAGE=$1
  dc up -d --no-deps lsp 2> /dev/null
  eventually "CLN answers" 60 cln lsp getinfo || return 1
  is "$(cln lsp getinfo | jq -r .id)" "$LSP_PUBKEY"
}

echo "== set up on $OLD_IMAGE"
timeout 180 docker compose pull -q --ignore-pull-failures 2> /dev/null || true
# the node key and the mixer's key both come from SEED (deploy/v2/init-cln.sh)
dc run --rm --no-deps -T --entrypoint sh lsp -c \
  "umask 077; mkdir -p /root/.lightning/regtest; perl -e 'print pack(\"H*\", \"$SEED\")' > /root/.lightning/regtest/hsm_secret"
dc run --rm --no-deps -T --entrypoint node wallet -e '
  const fs = require("fs"); fs.mkdirSync("/data/db", { recursive: true });
  const seed = require("crypto").randomBytes(32).toString("hex");
  fs.writeFileSync("/data/config.json", JSON.stringify({ seed, broker_url: "broker:1883", alias: "test", network: "regtest" }), { mode: 0o600 })'
dc up -d bitcoind lsp alice bob 2> /dev/null
for n in lsp alice bob; do eventually "$n is up" 60 cln $n getinfo; done
LSP_PUBKEY=$(cln lsp getinfo | jq -r .id); export LSP_PUBKEY
ALICE=$(cln alice getinfo | jq -r .id); BOB=$(cln bob getinfo | jq -r .id)

btc createwallet miner > /dev/null; MINER=$(btc getnewaddress); mine 101
for n in lsp alice; do btc sendtoaddress "$(cln $n newaddr bech32 | jq -r .bech32)" 0.5 > /dev/null; done
mine 1
for n in lsp alice; do eventually "$n is funded" 60 funded $n; done
cln alice connect "$LSP_PUBKEY" lsp 9735 > /dev/null; cln lsp connect "$BOB" bob 9735 > /dev/null
cln alice fundchannel "$LSP_PUBKEY" 5000000 > /dev/null; cln lsp fundchannel "$BOB" 5000000 > /dev/null
mine 6
dc up -d broker mixer 2> /dev/null
# a registration sent before the mixer listens is lost
eventually "the mixer is up" 60 mixer_listens
sleep 2
dc up -d wallet 2> /dev/null

# routing settings a box may have: neither touches the payments below
cln lsp -k askrene-disable-node layer=xpay node="$ALICE" > /dev/null
cln lsp -k askrene-update-channel layer=xpay short_channel_id_dir=1x1x1/0 enabled=false > /dev/null
checks "$(version)"

echo "== upgrade to $NEW_IMAGE"
start_lsp "$NEW_IMAGE"
checks "$(version)"

# Not a failure: a major version changes the database, and then going back
# needs the backup.
echo "== back to $OLD_IMAGE"
if (start_lsp "$OLD_IMAGE" && checks "back on $(version)"); then
  echo "Going back works without a backup."
else
  echo "Going back needs the backup."
fi
