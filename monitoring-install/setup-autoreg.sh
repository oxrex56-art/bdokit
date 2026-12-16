#!/usr/bin/env bash
# setup-autoreg.sh - run ONCE on the Zabbix server, after the web wizard.
# Makes the Zabbix server add new agents by itself (auto-registration):
#   agent with HostMetadata=Linux   -> group "Linux servers",   template "Linux by Zabbix agent active"
#   agent with HostMetadata=Windows -> group "Windows servers", template "Windows by Zabbix agent active"
# The agent scripts in this folder set HostMetadata for you, so after this
# a new agent shows up in Monitoring > Hosts within a minute or two.
#
#   sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/setup-autoreg.sh)"
#
# Asks for the Zabbix "Admin" web password (not stored anywhere).
# Optional: ZBX_URL=http://host:port/api_jsonrpc.php to point at a different URL.
set -euo pipefail

PY=""
for c in /usr/libexec/platform-python python3; do
  if command -v "$c" >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "Python not found (needed to talk to the Zabbix API)"; exit 1; }

if [ -z "${ZPW:-}" ]; then
  [ -t 0 ] || { echo "Run in a terminal (it asks for the Zabbix Admin password)"; exit 1; }
  read -rsp "Zabbix web password for user Admin: " ZPW; echo
fi
export ZPW ZBX_URL="${ZBX_URL:-}"

"$PY" - <<'PYEOF'
import json, os, sys, urllib.request

urls = [os.environ["ZBX_URL"]] if os.environ.get("ZBX_URL") else [
    "http://localhost/api_jsonrpc.php",
    "http://localhost:8080/api_jsonrpc.php",
    "http://localhost/zabbix/api_jsonrpc.php",
]
token = None
legacy_auth = False

def call(url, method, params):
    body = {"jsonrpc": "2.0", "method": method, "params": params, "id": 1}
    headers = {"Content-Type": "application/json-rpc"}
    if token:
        headers["Authorization"] = "Bearer " + token
        if legacy_auth:
            body["auth"] = token
    req = urllib.request.Request(url, json.dumps(body).encode(), headers)
    with urllib.request.urlopen(req, timeout=20) as r:
        res = json.load(r)
    if "error" in res:
        e = res["error"]
        raise RuntimeError("%s: %s" % (method, e.get("data") or e.get("message")))
    return res["result"]

url = version = None
for u in urls:
    try:
        version = call(u, "apiinfo.version", {})
        url = u
        break
    except Exception:
        pass
if not url:
    print("[ERROR] Cannot reach the Zabbix API on this machine.")
    print("        Finish the web setup wizard first, then run this again.")
    sys.exit(1)
major, minor = (int(x) for x in version.split(".")[:2])
legacy_auth = (major, minor) < (6, 4)
print("Zabbix API %s at %s" % (version, url))

user_key = "username" if (major, minor) >= (5, 4) else "user"
try:
    token = call(url, "user.login", {user_key: "Admin", "password": os.environ["ZPW"]})
except RuntimeError as e:
    print("[ERROR] Login failed for Admin. Check the password you use on the Zabbix web page.")
    sys.exit(1)

def group_id(name):
    g = call(url, "hostgroup.get", {"filter": {"name": [name]}, "output": ["groupid"]})
    if g:
        return g[0]["groupid"]
    return call(url, "hostgroup.create", {"name": name})["groupids"][0]

def template_id(names):
    for n in names:
        t = call(url, "template.get", {"filter": {"host": [n]}, "output": ["templateid"]})
        if t:
            return t[0]["templateid"], n
    raise RuntimeError("template not found: " + " / ".join(names))

RULES = [
    ("Linux",   "Linux servers",   ["Linux by Zabbix agent active", "Linux by Zabbix agent"]),
    ("Windows", "Windows servers", ["Windows by Zabbix agent active", "Windows by Zabbix agent"]),
]
ok = True
for meta, group, templates in RULES:
    name = "Auto-register %s agents" % meta
    try:
        if call(url, "action.get", {"filter": {"name": [name]}, "output": ["actionid"]}):
            print("[OK] %s already exists" % name)
            continue
        gid = group_id(group)
        tid, tname = template_id(templates)
        call(url, "action.create", {
            "name": name,
            "eventsource": 2,
            "status": 0,
            "filter": {"evaltype": 0, "conditions": [
                {"conditiontype": 24, "operator": 2, "value": meta}]},
            "operations": [
                {"operationtype": 2},
                {"operationtype": 4, "opgroup": [{"groupid": gid}]},
                {"operationtype": 6, "optemplate": [{"templateid": tid}]},
            ],
        })
        print("[OK] %s -> group '%s', template '%s'" % (name, group, tname))
    except RuntimeError as e:
        ok = False
        print("[ERROR] %s: %s" % (name, e))

try:
    call(url, "user.logout", [])
except Exception:
    pass

if ok:
    print("\nDone. New agents appear in Monitoring > Hosts within 1-2 minutes.")
    print("Agents installed earlier: run their install command again once, so they")
    print("pick up HostMetadata and register.")
sys.exit(0 if ok else 1)
PYEOF
