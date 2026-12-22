#!/bin/bash
# thread-outage-snapshot.sh — freeze the state of the Thread/Matter side while an
# outage is still happening, BEFORE anything gets restarted (border router,
# server, ...). Restarting heals the symptom and destroys the evidence; this
# captures what a post-mortem needs:
#
#   * which devices matter-server reports unavailable, and whether each one is
#     still announced in mDNS (announced = alive on the network, MISSING = detached)
#   * live (not cached!) Thread partition id / leader of every reachable router —
#     the server's cached 0/53/9 values go stale and must not be trusted
#   * the border routers advertised right now (_meshcop._udp) + route table for the
#     mesh prefix + link-local neighbours on the LAN interface and whether they answer
#   * the route keeper's log/census and the last hour of server availability events
#   * ping results for every unavailable device's mesh address, flagged when that
#     address is still in an OLD mesh prefix (the device missed a prefix change)
#   * the last mesh prefix changes from the route keeper log
#
# Read-only: sends nothing but read_attribute/get_nodes to the local server, pings
# and mDNS queries. Output: ~/Library/Logs/MatterServer/snapshots/<timestamp>/
# (summary.txt is printed at the end).
#
# Usage: Scripts/thread-outage-snapshot.sh [label]
set -u

LABEL="${1:-}"
IFACE="${THREAD_IFACE:-en9}"
LOG="${MATTER_LOG:-$HOME/Library/Logs/MatterServer/matter-server.log}"
OUT="${SNAPSHOT_DIR:-$HOME/Library/Logs/MatterServer/snapshots}/$(date +%Y%m%d-%H%M%S)${LABEL:+-$LABEL}"
HA_REGISTRY="${HA_DEVICE_REGISTRY:-$HOME/Library/HomeAssistant/config/.storage/core.device_registry}"
WS_URL="${MATTER_WS:-ws://127.0.0.1:5580/ws}"
mkdir -p "$OUT"

# bundled node + the server's node_modules (provides `ws`)
NODE="${NODE_BIN:-}"
if [ -z "$NODE" ]; then
  for c in "$HOME/Git/matter-server/dist/MatterServer.app" /Applications/MatterServer.app; do
    [ -x "$c/Contents/Resources/Runtime/node/bin/node" ] && NODE="$c/Contents/Resources/Runtime/node/bin/node" && break
  done
fi
SERVER_DIR="${MATTER_SERVER_DIR:-$HOME/Library/Application Support/MatterServer/runtime/server}"
[ -n "$NODE" ] && [ -d "$SERVER_DIR" ] || { echo "node or server dir not found (set NODE_BIN / MATTER_SERVER_DIR)" >&2; exit 1; }

echo "Snapshot -> $OUT"
{ date '+%F %T %Z'; uptime; sw_vers -productVersion; } > "$OUT/00-system.txt" 2>&1

# --- 1. server view: all nodes (+ live reads of the Thread partition) --------
cat > "$OUT/.ws.mjs" <<'EOF'
import { createRequire } from 'module';
import fs from 'fs';
const [, , url, outFile] = process.argv;
const require = createRequire(process.cwd() + '/x.js');
const WebSocket = require('ws');
const ws = new WebSocket(url);
const result = { nodes: [], live: {} };
let pending = 0, phase = 'nodes';
const finish = () => { fs.writeFileSync(outFile, JSON.stringify(result)); process.exit(0); };
setTimeout(finish, 60000);
ws.on('open', () => ws.send(JSON.stringify({ message_id: 'nodes', command: 'get_nodes' })));
ws.on('message', (d) => {
  const m = JSON.parse(d.toString());
  if (m.message_id === 'nodes') {
    result.nodes = m.result;
    // routers/REEDs that answer: read partition id + leader router id LIVE
    for (const n of result.nodes) {
      if (!n.available || ![4, 5, 6].includes(n.attributes['0/53/1'])) continue;
      for (const p of ['0/53/9', '0/53/13']) {
        pending++;
        ws.send(JSON.stringify({ message_id: `${n.node_id}|${p}`, command: 'read_attribute', args: { node_id: n.node_id, attribute_path: p } }));
      }
    }
    if (pending === 0) finish();
  } else if (m.message_id && m.message_id.includes('|')) {
    const [id, p] = m.message_id.split('|');
    (result.live[id] ??= {})[p] = m.result ? Object.values(m.result)[0] : 'ERR';
    if (--pending === 0) finish();
  }
});
EOF
( cd "$SERVER_DIR" && "$NODE" "$OUT/.ws.mjs" "$WS_URL" "$OUT/nodes.json" ) 2>"$OUT/01-ws-errors.txt" \
  || echo "WARN: could not query matter-server (is it running?)" | tee -a "$OUT/01-ws-errors.txt"

# --- 2. network view: mDNS, routes, neighbours --------------------------------
browse() { # <outfile> <seconds> <dns-sd args...>
  local f="$1" s="$2"; shift 2
  dns-sd "$@" > "$f" 2>&1 & local p=$!; sleep "$s"; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null
}
browse "$OUT/10-meshcop-border-routers.txt" 8 -Z _meshcop._udp local. &
browse "$OUT/11-matter-announced.txt" 8 -B _matter._tcp local. &
wait
{ echo "## inet6 routes (fd..)"; netstat -rn -f inet6 | grep -iE '^(Destination|fd)'; echo; echo "## $IFACE"; ifconfig "$IFACE" 2>&1 | grep -E 'status|inet6 (fd|2)'; echo; echo "## ndp neighbours on $IFACE"; ndp -an | grep -E "Neighbor|$IFACE"; } > "$OUT/12-routes-neighbours.txt" 2>&1

# --- 3. route keeper + server events -------------------------------------------
{ echo "## keeper log (last 40)"; tail -n 40 /var/log/thread-route-keeper.log 2>&1; echo; echo "## census"; cat /var/db/thread-route-keeper/* 2>&1; } > "$OUT/20-route-keeper.txt"
since=$(date -v-60M '+%F %H:%M')
tail -c 40000000 "$LOG" | sed -E 's/\x1b\[[0-9;]*m//g' \
  | awk -v s="$since" '($1" "substr($2,1,5)) >= s' \
  | grep -aE 'ClientNode .* is (on|off)line|availability changed|Probe .*failed|prefix|BR instance' | cut -c1-240 \
  > "$OUT/21-server-events-last-hour.txt"

grep -a 'mesh prefix changed' /var/log/thread-route-keeper.log 2>/dev/null | tail -n 5 > "$OUT/22-prefix-changes.txt"

# --- 4. evaluation -----------------------------------------------------------------
python3 -I - "$OUT" "$HA_REGISTRY" "$IFACE" "$(cd "$(dirname "$0")" && pwd)" <<'EOF' | tee "$OUT/summary.txt"
import ipaddress, json, os, re, subprocess, sys, collections, concurrent.futures as cf
out, reg_path, iface, script_dir = sys.argv[1:5]
try: data = json.load(open(out + '/nodes.json'))
except Exception: print('matter-server not reachable - no node data'); data = {'nodes': [], 'live': {}}
nodes = {n['node_id']: n for n in data['nodes']}
names = {}
try:
    for d in json.load(open(reg_path))['data']['devices']:
        for i in d['identifiers']:
            if i[0] == 'matter' and 'MatterNodeDevice' in i[1]:
                names[int(i[1].split('-')[1], 16)] = '%s (%s)' % (d.get('name_by_user') or d['name'], d.get('area_id'))
except Exception: pass
announced = open(out + '/11-matter-announced.txt', errors='ignore').read()
# other fabrics (Apple Home's Shellys, ...) show up in the same browse: ours is the
# one whose instance names match matter-server's node ids
cands = collections.Counter()
for f in set(re.findall(r'([0-9A-F]{16})-[0-9A-F]{16}', announced)):
    cands[f] = sum(1 for i in nodes if '%s-%016X' % (f, i) in announced)
fabric = cands.most_common(1)[0][0] if cands and cands.most_common(1)[0][1] else None

print('=== Zusammenfassung', open(out + '/00-system.txt').readline().strip())
un = sorted(i for i, n in nodes.items() if not n['available'])
print('matter-server: %d/%d Geraete nicht erreichbar' % (len(un), len(nodes)))

def ping(addr):
    r = subprocess.run(['ping6', '-c', '3', '-i', '1', addr], capture_output=True, text=True)
    m = re.search(r'(\d+) packets received', r.stdout)
    return int(m.group(1)) if m else 0

def dnssd(args, secs):
    # dns-sd never exits and block-buffers on pipes: write to a file, terminate after `secs`
    import tempfile, time
    with tempfile.TemporaryFile() as f:
        pr = subprocess.Popen(['dns-sd'] + args, stdout=f, stderr=subprocess.STDOUT)
        time.sleep(secs); pr.terminate(); pr.wait()
        f.seek(0); return f.read().decode(errors='ignore')

def resolve(nid):
    inst = '%s-%016X' % (fabric, nid)
    h = re.search(r'reached at (\S+?):\d+', dnssd(['-L', inst, '_matter._tcp', 'local.'], 4))
    if not h: return nid, None, []
    g = dnssd(['-G', 'v6', h.group(1)], 3)
    return nid, h.group(1), sorted(set(re.findall(r'(?i)\b(fd[0-9a-f:]{10,})', g)))

def prefix64(addr):
    # "fd76:311e:1024:1" - spelled like netstat/route do it
    n = ipaddress.ip_address(addr)
    return ':'.join('%x' % ((int(n) >> (112 - 16 * i)) & 0xffff) for i in range(4))

# The mesh gets a new prefix now and then, and a device that misses the change keeps
# announcing its old address: pinging that one fails no matter what. So first learn
# the CURRENT prefix from devices that are reachable (mains routers preferred).
refs = sorted((i for i, n in nodes.items() if n['available'] and '0/53/1' in n['attributes']),
              key=lambda i: (nodes[i]['attributes']['0/53/1'] not in (5, 6), i))[:6]
res = {}
if un and fabric:
    with cf.ThreadPoolExecutor(8) as p:
        for nid, host, addrs in p.map(resolve, refs + un[:16]): res[nid] = (host, addrs)
votes = collections.Counter(x for i in refs for x in {prefix64(a) for a in res.get(i, (None, []))[1]})
current = votes.most_common(1)[0][0] if votes else None

# address to ping per unavailable device: the one in the current prefix, if it has one
target, stale = {}, set()
for i in un:
    addrs = res.get(i, (None, []))[1]
    good = [a for a in addrs if prefix64(a) == current]
    if good: target[i] = good[0]
    elif addrs:
        target[i] = addrs[0]
        if current: stale.add(i)
pings = {}
with cf.ThreadPoolExecutor(8) as p:
    futs = {i: p.submit(ping, a) for i, a in target.items()}
    for i, f in futs.items(): pings[i] = f.result()
if un:
    print('aktuelles Mesh-Praefix (von erreichbaren Geraeten): %s' % (current + '::/64' if current else 'unbekannt'))
for i in un:
    inst = '%s-%016X' % (fabric, i) if fabric else ''
    ann = 'mDNS angekuendigt' if inst and inst in announced else 'mDNS FEHLT (abgehaengt?)'
    role = nodes[i]['attributes'].get('0/53/1')
    pg = 'ping %s: %d/3' % (target[i].lower(), pings.get(i, 0)) if i in target else 'keine Adresse aufloesbar'
    if i in stale: pg += '  <- VERALTETES Praefix (Ping aussagelos)'
    print('  %4d %-40s role=%s  %s  %s' % (i, names.get(i, '?'), role, ann, pg))
if stale:
    print('  >>> %d von %d haben den Praefixwechsel nicht mitbekommen' % (len(stale), len(un)))

changes = [l.split(' \u2014 ')[0].rstrip() for l in open(out + '/22-prefix-changes.txt', errors='ignore')]
if changes:
    print('\n--- Letzte Praefixwechsel (Route-Keeper)')
    for l in changes: print('  ', l)

# only current-prefix addresses are worth a path test
targets = [target[i] for i in un if i in target and i not in stale][:6]
if targets and current:
    print('\n--- Pfad-Test (als root, waehrend der Ausfall noch laeuft): prueft, ob die Geraete ueber einen anderen Border Router erreichbar sind')
    print('  sudo %s/thread-path-test.sh %s %s' % (script_dir, current, ' '.join(a.lower() for a in targets)))
elif stale:
    print('\n--- Pfad-Test entfaellt: keine der Adressen liegt im aktuellen Praefix')

print('\n--- Thread-Partition LIVE (nur erreichbare Router/REEDs; Cache ist unzuverlaessig)')
c = collections.Counter((v.get('0/53/9'), v.get('0/53/13')) for v in data['live'].values())
for (pid, lid), k in c.most_common(): print('  Partition %s Leader-RouterId %s: %d Router' % (pid, lid, k))
if len(c) > 1: print('  >>> MEHRERE Partitionen live - Mesh ist geteilt!')
elif c: print('  einheitlich (eine Partition)')

print('\n--- Border Router (mDNS _meshcop._udp)')
names_br = sorted(set(re.findall(r'^_meshcop\._udp\s+PTR\s+(.+?)\s*$', open(out + '/10-meshcop-border-routers.txt', errors='ignore').read(), re.M)))
for n in names_br: print('  ', n.replace('._meshcop._udp', '').replace('\\032', ' '))
print('  (%d gefunden)' % len(names_br))

print('\n--- Route/Nachbarn auf', iface)
for l in open(out + '/12-routes-neighbours.txt'):
    if re.match(r'^fd[0-9a-f:]+/64', l) or 'status' in l: print('  ', l.rstrip())
nb = re.findall(r'^(fe80::\S+)%' + iface, open(out + '/12-routes-neighbours.txt').read(), re.M)
if nb:
    with cf.ThreadPoolExecutor(8) as p:
        rs = list(p.map(lambda a: (a, subprocess.run(['ping6', '-c', '2', '-i', '1', '%s%%%s' % (a, iface)], capture_output=True, text=True).stdout), nb))
    dead = [a for a, o in rs if not re.search(r'[1-9]\d* packets received', o)]
    print('   %d/%d link-local-Nachbarn antworten%s' % (len(rs) - len(dead), len(rs), (' - KEINE Antwort: ' + ', '.join(dead)) if dead else ''))
print('\nDateien in', out)
EOF
rm -f "$OUT/.ws.mjs"
