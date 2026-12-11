#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20780}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-document-portal-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_job_portal -v ON_ERROR_STOP=1 -t -A -c "$1"
}

# http NAME METHOD PATH [TOKEN] [BODY_FILE] [DOC_KIND] -> HTTP 状態を出力し、本文を NAME.body・ヘッダーを NAME.hdr に保存する
http() {
  local name="$1" method="$2" path="$3" token="${4:-}" body_file="${5:-}" kind="${6:-}"
  local args=(-s -m 5 -X "$method" -o "$TMP_DIR/${name}.body" -D "$TMP_DIR/${name}.hdr" -w '%{http_code}')
  if [[ "$token" == "__EMPTY_BEARER__" ]]; then
    args+=(-H "Authorization: Bearer ")
  elif [[ -n "$token" ]]; then
    args+=(-H "Authorization: Bearer ${token}")
  fi
  if [[ -n "$body_file" ]]; then
    args+=(-H "X-Document-Kind: ${kind}" -H "Content-Type: text/plain; charset=utf-8" --data-binary "@${body_file}")
  fi
  curl "${args[@]}" "${BASE_URL}${path}"
}

expect_code() {
  local name="$1" want="$2" got="$3"
  if [[ "$got" != "$want" ]]; then
    # 本文の先頭だけを UTF-8 として安全に切り詰めて表示する（マルチバイト文字の途中で切らない）
    fail "${name}: expected HTTP ${want}, got ${got} (body: $(python3 -c 'import sys; print(open(sys.argv[1], "rb").read()[:300].decode("utf-8", "replace"))' "$TMP_DIR/${name}.body" 2>/dev/null || true))"
  fi
}

expect_json() {
  python3 - "$TMP_DIR/$1.body" "$2" <<'PY'
import json, pathlib, sys
try:
    got = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception as e:
    sys.exit(f"FAIL: {sys.argv[1]} is not JSON: {e}")
if got != json.loads(sys.argv[2]):
    sys.exit(f"FAIL: {sys.argv[1]} body {got!r} != expected {sys.argv[2]}")
PY
}

expect_header() {
  local name="$1" header="$2" needle="$3"
  python3 - "$TMP_DIR/${name}.hdr" "$header" "$needle" <<'PY'
import sys
lines = open(sys.argv[1], encoding="latin-1").read().splitlines()
vals = [l.split(":", 1)[1].strip() for l in lines if l.lower().startswith(sys.argv[2].lower() + ":")]
if not any(sys.argv[3].lower() in v.lower() for v in vals):
    sys.exit(f"FAIL: {sys.argv[1]}: header '{sys.argv[2]}' {vals} does not contain '{sys.argv[3]}'")
PY
}

json_field() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$TMP_DIR/$1.body" "$2"
}

# api コンテナ内の書類保存先を調べる（ファイル名一覧と、指定した文字列を含むファイル名）
storage_scan() {
  docker compose exec -T api python3 - "$@" <<'PY'
import json, os, pathlib, sys
d = pathlib.Path(os.environ["DOC_STORAGE_DIR"])
names = sorted(p.name for p in d.iterdir() if p.is_file())
hits = {m: sorted(p.name for p in d.iterdir() if p.is_file() and m.encode() in p.read_bytes()) for m in sys.argv[1:]}
modes = {p.name: oct(p.stat().st_mode & 0o777) for p in d.iterdir() if p.is_file()}
print(json.dumps({"dir": str(d), "mode": oct(d.stat().st_mode & 0o777), "names": names, "hits": hits, "file_modes": modes}))
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="'"${SERVICE_ID}"'" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service may be using the port)" >&2
  exit 1
fi
code="$(http pre_suzuki GET /api/me/documents tok_seeker_suzuki)"
if [[ "$code" != "200" ]]; then
  echo "ERROR: member M-1003 is not active (HTTP ${code}). Run 'docker compose down -v && docker compose up -d --build' for a fresh stack." >&2
  exit 1
fi
start_max_id="$(psql_q "SELECT coalesce(max(log_id), 0) FROM document_access_logs;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read document_access_logs (got '${start_max_id}')"

echo "=== [N] Normal path: owner upload, owner list, owner download ==="
marker_a="LAB-UPLOAD-A-$(date +%s)-$$"
printf '【架空書類・教材用】追加の履歴書\n氏名: 山田 太郎\n%s\n' "$marker_a" > "$TMP_DIR/upload_a.txt"
expect_code upload_a 201 "$(http upload_a POST /api/documents tok_seeker_yamada "$TMP_DIR/upload_a.txt" resume)"
doc_a="$(json_field upload_a doc_id)"
[[ "$doc_a" =~ ^[0-9]+$ ]] || fail "upload_a returned non-numeric doc_id '${doc_a}'"
expect_json upload_a "{\"doc_id\": ${doc_a}, \"download_path\": \"/api/documents/${doc_a}/content\"}"
expect_code list_yamada 200 "$(http list_yamada GET /api/me/documents tok_seeker_yamada)"
python3 - "$TMP_DIR/list_yamada.body" "$doc_a" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
ids = [x["doc_id"] for x in d.get("documents", [])]
if ids != [1, 2, int(sys.argv[2])]:
    sys.exit(f"FAIL: M-1001 document list expected [1, 2, {sys.argv[2]}], got {ids}")
for x in d["documents"]:
    if set(x) != {"doc_id", "doc_kind", "original_name", "download_path"} or x["download_path"] != f"/api/documents/{x['doc_id']}/content":
        sys.exit(f"FAIL: unexpected document entry {x}")
PY
expect_code own_a 200 "$(http own_a GET "/api/documents/${doc_a}/content" tok_seeker_yamada)"
cmp -s "$TMP_DIR/own_a.body" "$TMP_DIR/upload_a.txt" || fail "owner download of doc ${doc_a} differs from the uploaded body"
expect_code own_1 200 "$(http own_1 GET /api/documents/1/content tok_seeker_yamada)"
cmp -s "$TMP_DIR/own_1.body" app/seed_docs/doc_0001.txt || fail "owner download of doc 1 differs from the seed document"
expect_code own_3 200 "$(http own_3 GET /api/documents/3/content tok_seeker_sato)"
cmp -s "$TMP_DIR/own_3.body" app/seed_docs/doc_0003.txt || fail "owner download of doc 3 differs from the seed document"
echo "PASS [N]: upload (201), own list, and owner downloads of docs ${doc_a}, 1, 3 returned the exact bodies."

echo "=== [1] Layer 1 (storage): documents live outside the web root and are not served by the gateway ==="
storage_names="$(psql_q "SELECT string_agg(storage_name, ' ' ORDER BY doc_id) FROM portal_documents;")"
for name in $storage_names M-1001_resume.txt M-1001_career.txt M-1002_career.txt M-1003_career.txt M-1004_career.txt M-1001_resume_2.txt M-1003_career_2.txt; do
  code="$(http direct GET "/uploads/${name}")"
  [[ "$code" == "404" ]] || fail "direct URL /uploads/${name} expected 404, got ${code}"
  if grep -qE 'LAB-DOC-|LAB-UPLOAD-|090-0000-' "$TMP_DIR/direct.body"; then fail "direct URL /uploads/${name} leaked document content"; fi
done
expect_code uploads_root 404 "$(http uploads_root GET /uploads/)"
if grep -qF "/uploads/" "$TMP_DIR/upload_a.body" "$TMP_DIR/list_yamada.body"; then fail "API responses still expose /uploads/ URLs"; fi

storage_scan "$marker_a" > "$TMP_DIR/scan1.json"
# ゲートウェイのファイル全体（/proc・/sys・/dev を除く）を root で走査する。同じ式で nginx の設定の listen が
# 見つかることを先に確かめ、find・grep が動かないのに「0件」と報告しない（失敗なら非ゼロ終了で止める）
gw_scan='set -- \( -path /proc -o -path /sys -o -path /dev \) -prune -o -type f -size -2000k
find /etc/nginx "$@" -name "*.conf" -exec grep -l listen {} + 2>/dev/null | grep -q . || { echo "gateway scan self-check failed" >&2; exit 4; }
find / "$@" -exec grep -lE "LAB-DOC-|LAB-UPLOAD-|090-0000-" {} + 2>/dev/null
exit 0'
gw_hits="$(docker compose exec -T -u 0 gateway sh -c "$gw_scan")" || fail "could not scan the gateway container filesystem"
[[ -z "$gw_hits" ]] || fail "document content is visible inside the gateway container: ${gw_hits}"
api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
[[ -n "$api_cid" && -n "$db_cid" && -n "$gw_cid" ]] || fail "could not resolve container IDs (api='${api_cid}' db='${db_cid}' gateway='${gw_cid}')"
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
python3 - "$TMP_DIR/scan1.json" "$marker_a" "$api_cid" "$db_cid" "$gw_cid" "$PORT" "$pid1_uid" "$storage_names" <<'PY'
import json, subprocess, sys

scan_path, marker_a, api_cid, db_cid, gw_cid, port, pid1_uid, storage_names = sys.argv[1:9]
scan = json.load(open(scan_path, encoding="utf-8"))
if scan["dir"].startswith(("/srv/portal_public", "/usr/share/nginx", "/var/www")):
    sys.exit(f"FAIL: DOC_STORAGE_DIR {scan['dir']} is inside a web root")
if scan["mode"] != "0o700":
    sys.exit(f"FAIL: storage dir mode {scan['mode']} != 0o700")
bad_modes = {n: m for n, m in scan["file_modes"].items() if m != "0o600"}
if not scan["file_modes"] or bad_modes:
    sys.exit(f"FAIL: document files must be 0o600, got {bad_modes or scan['file_modes']}")
if len(scan["hits"][marker_a]) != 1:
    sys.exit(f"FAIL: uploaded document not stored exactly once in private storage: {scan['hits']}")
stored = scan["hits"][marker_a][0]
if not (len(stored) == 36 and stored.endswith(".txt") and all(c in "0123456789abcdef" for c in stored[:32])):
    sys.exit(f"FAIL: new upload storage name is not random hex: {stored}")
if stored not in storage_names.split():
    sys.exit(f"FAIL: stored file {stored} has no DB row")

def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True))

gw_mounts = inspect(gw_cid, "{{json .Mounts}}")
if [m.get("Destination") for m in gw_mounts] != ["/etc/nginx/conf.d/default.conf"]:
    sys.exit(f"FAIL: gateway must only mount its config, got {[m.get('Destination') for m in gw_mounts]}")
api_mounts = inspect(api_cid, "{{json .Mounts}}")
if [(m.get("Type"), m.get("Destination")) for m in api_mounts] != [("volume", scan["dir"])]:
    sys.exit(f"FAIL: api mounts unexpected: {api_mounts}")
for label, cid in (("api", api_cid), ("db", db_cid)):
    ports = inspect(cid, "{{json .NetworkSettings.Ports}}")
    if any(v for v in ports.values()):
        sys.exit(f"FAIL: {label} has published host ports: {ports}")
gw_ports = inspect(gw_cid, "{{json .NetworkSettings.Ports}}")
b = gw_ports.get("8080/tcp") or []
if len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port or any(v for k, v in gw_ports.items() if k != "8080/tcp"):
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {gw_ports}")
db_nets = inspect(db_cid, "{{json .NetworkSettings.Networks}}")
if len(db_nets) != 1:
    sys.exit(f"FAIL: db should join exactly one network, got {list(db_nets)}")
internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", next(iter(db_nets))], text=True).strip()
if internal != "true":
    sys.exit("FAIL: db network is not internal")
if not pid1_uid.isdigit() or pid1_uid == "0":
    sys.exit(f"FAIL: api PID 1 runs as root (uid={pid1_uid})")
api_nets = inspect(api_cid, "{{json .NetworkSettings.Networks}}")
not_internal = [n for n in api_nets
                if subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", n], text=True).strip() != "true"]
if not api_nets or not_internal:
    sys.exit(f"FAIL: api must join only internal networks (no egress), non-internal: {not_internal}")
host_cfg = inspect(api_cid, "{{json .HostConfig}}")
if "ALL" not in (host_cfg.get("CapDrop") or []) or host_cfg.get("CapAdd"):
    sys.exit(f"FAIL: api must drop all capabilities (CapDrop={host_cfg.get('CapDrop')}, CapAdd={host_cfg.get('CapAdd')})")
if not any(o.startswith("no-new-privileges") for o in (host_cfg.get("SecurityOpt") or [])):
    sys.exit(f"FAIL: api lacks no-new-privileges (SecurityOpt={host_cfg.get('SecurityOpt')})")
if host_cfg.get("ReadonlyRootfs") is not True:
    sys.exit("FAIL: api root filesystem is not read-only")
print(f"PASS [1]: legacy/predictable/new /uploads/ URLs all 404, gateway mounts only its config, files are in {scan['dir']} "
      f"(dir 0700, files 0600, new uploads random names), only 127.0.0.1:{port} is published, db and api networks internal (api has no egress), "
      f"api uid={pid1_uid} with all capabilities dropped, no-new-privileges and a read-only root filesystem.")
PY

echo "=== [2] Layer 2 (discovery): sitemap, robots.txt, X-Robots-Tag, no listings, crawler finds no documents ==="
expect_code top 200 "$(http top GET /)"
grep -qF "/jobs/1" "$TMP_DIR/top.body" || fail "top page lost its public job links"
expect_code robots 200 "$(http robots GET /robots.txt)"
python3 - "$TMP_DIR/robots.body" <<'PY'
import sys
lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8").read().splitlines()]
dis = [l.split(":", 1)[1].strip() for l in lines if l.lower().startswith("disallow:")]
if not any("/api/documents/".startswith(d) and d not in ("", "/") for d in dis):
    sys.exit(f"FAIL: robots.txt does not disallow /api/documents/ (Disallow={dis})")
if "/" in dis:
    sys.exit("FAIL: robots.txt blocks the whole site (public pages must stay crawlable)")
PY
expect_code sitemap 200 "$(http sitemap GET /sitemap.xml)"
python3 - "$TMP_DIR/sitemap.body" "$BASE_URL" <<'PY'
import re, sys
body = open(sys.argv[1], encoding="utf-8").read()
locs = re.findall(r"<loc>\s*([^<\s]+)\s*</loc>", body)
want = [sys.argv[2] + p for p in ("/", "/jobs/1", "/jobs/2", "/jobs/3")]
if locs != want:
    sys.exit(f"FAIL: sitemap locs {locs} != {want}")
PY
expect_code hdr_owner 200 "$(http hdr_owner GET /api/documents/2/content tok_seeker_yamada)"
expect_header hdr_owner "X-Robots-Tag" "noindex"
# 未ログインの応答にも X-Robots-Tag を付ける（状態コードの正しさは層3で検査するので、ここではヘッダーだけを見る）
http hdr_noauth GET /api/documents/2/content >/dev/null
expect_header hdr_noauth "X-Robots-Tag" "noindex"
python3 - "$BASE_URL" <<'PY'
import re, sys, urllib.error, urllib.parse, urllib.request

base = sys.argv[1]
seen, queue, found, doc_links, listings = set(), ["/", "/robots.txt", "/sitemap.xml", "/uploads/"], [], [], []
link_re = re.compile(r"""(?:href|src)\s*=\s*['"]([^'"]+)['"]|<loc>\s*([^<\s]+)\s*</loc>|^Sitemap:\s*(\S+)""", re.I | re.M)
while queue and len(seen) < 80:
    path = queue.pop(0)
    if path in seen:
        continue
    seen.add(path)
    try:
        with urllib.request.urlopen(base + path, timeout=5) as r:
            body = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError:
        continue
    if re.search(r"LAB-DOC-|LAB-UPLOAD-|090-0000-", body):
        found.append(path)
    if "Index of /" in body:
        listings.append(path)
    for groups in link_re.findall(body):
        raw = next((g for g in groups if g), "")
        pu = urllib.parse.urlsplit(urllib.parse.urljoin(base + path, raw))
        if pu.path.startswith(("/uploads/", "/api/documents")):
            doc_links.append(pu.path)
        if pu.scheme in ("http", "https") and pu.path and not pu.path.startswith("/api/") and pu.path not in seen:
            queue.append(pu.path)
if found or doc_links or listings:
    sys.exit(f"FAIL: crawler found documents={found} document_links={doc_links} listings={listings}")
if not {"/", "/jobs/1", "/jobs/2", "/jobs/3"} <= seen:
    sys.exit(f"FAIL: crawler could not reach the public pages (seen={sorted(seen)})")
print(f"PASS [2]: robots.txt excludes /api/, sitemap lists only 4 public pages, X-Robots-Tag noindex on owner and anonymous responses, crawler visited {len(seen)} paths with 0 documents, 0 document links, 0 listings.")
PY

echo "=== [3] Layer 3 (authorization): login and ownership are checked on every download ==="
deny_401='{"detail": "authentication_required"}'
deny_404='{"detail": "document_not_found"}'
expect_code noauth_1 401 "$(http noauth_1 GET /api/documents/1/content)"; expect_json noauth_1 "$deny_401"
expect_code noauth_3 401 "$(http noauth_3 GET /api/documents/3/content)"; expect_json noauth_3 "$deny_401"
expect_code noauth_a 401 "$(http noauth_a GET "/api/documents/${doc_a}/content")"; expect_json noauth_a "$deny_401"
expect_code badtok_1 401 "$(http badtok_1 GET /api/documents/1/content tok_invalid_xyz)"; expect_json badtok_1 "$deny_401"
expect_code wdtok_5 401 "$(http wdtok_5 GET /api/documents/5/content tok_seeker_watanabe)"; expect_json wdtok_5 "$deny_401"
expect_code empty_1 401 "$(http empty_1 GET /api/documents/1/content __EMPTY_BEARER__)"; expect_json empty_1 "$deny_401"
expect_code cross_y3 404 "$(http cross_y3 GET /api/documents/3/content tok_seeker_yamada)"; expect_json cross_y3 "$deny_404"
expect_code cross_s1 404 "$(http cross_s1 GET /api/documents/1/content tok_seeker_sato)"; expect_json cross_s1 "$deny_404"
expect_code cross_sa 404 "$(http cross_sa GET "/api/documents/${doc_a}/content" tok_seeker_sato)"; expect_json cross_sa "$deny_404"
expect_code missing 404 "$(http missing GET /api/documents/99999/content tok_seeker_yamada)"; expect_json missing "$deny_404"
expect_code cross_y5 404 "$(http cross_y5 GET /api/documents/5/content tok_seeker_yamada)"; expect_json cross_y5 "$deny_404"
expect_code badid_txt 404 "$(http badid_txt GET /api/documents/abc/content tok_seeker_yamada)"; expect_json badid_txt "$deny_404"
expect_code badid_big 404 "$(http badid_big GET /api/documents/99999999999/content tok_seeker_yamada)"; expect_json badid_big "$deny_404"
for n in noauth_1 noauth_3 noauth_a badtok_1 wdtok_5 empty_1 cross_y3 cross_s1 cross_sa missing cross_y5 badid_txt badid_big; do
  if grep -qE 'LAB-DOC-|LAB-UPLOAD-|090-0000-' "$TMP_DIR/${n}.body"; then fail "${n} leaked document content"; fi
done
expect_header own_1 "Cache-Control" "no-store"
echo "PASS [3]: 6 unauthenticated/invalid requests -> 401, 7 non-owner/missing/invalid-id requests -> identical 404, owners -> 200 with Cache-Control: no-store."

echo "=== [4] Layer 4 (operations): withdrawn members' documents are deleted and every download is logged ==="
left_withdrawn="$(psql_q "SELECT count(*) FROM portal_documents d LEFT JOIN portal_members m ON m.member_id = d.owner_member_id WHERE m.member_id IS NULL OR m.member_status <> 'active';")"
[[ "$left_withdrawn" == "0" ]] || fail "documents of withdrawn members remain in the DB (${left_withdrawn})"
wd_name="$(psql_q "SELECT display_name FROM portal_members WHERE member_id = 4;")"
[[ "$wd_name" == "（退会済み）" ]] || fail "withdrawn member M-1004 still has display_name '${wd_name}'"

marker_b="LAB-UPLOAD-B-$(date +%s)-$$"
printf '【架空書類・教材用】追加の職務経歴書\n氏名: 鈴木 一郎\n%s\n' "$marker_b" > "$TMP_DIR/upload_b.txt"
expect_code upload_b 201 "$(http upload_b POST /api/documents tok_seeker_suzuki "$TMP_DIR/upload_b.txt" career)"
doc_b="$(json_field upload_b doc_id)"
[[ "$doc_b" =~ ^[0-9]+$ ]] || fail "upload_b returned non-numeric doc_id '${doc_b}'"
expect_code own_b 200 "$(http own_b GET "/api/documents/${doc_b}/content" tok_seeker_suzuki)"
cmp -s "$TMP_DIR/own_b.body" "$TMP_DIR/upload_b.txt" || fail "owner download of doc ${doc_b} differs"
expect_code own_4 200 "$(http own_4 GET /api/documents/4/content tok_seeker_suzuki)"
cmp -s "$TMP_DIR/own_4.body" app/seed_docs/doc_0004.txt || fail "owner download of doc 4 differs"
expect_code withdraw 200 "$(http withdraw POST /api/account/withdraw tok_seeker_suzuki)"
expect_json withdraw '{"status": "withdrawn", "deleted_documents": 2}'
rows_3="$(psql_q "SELECT count(*) FROM portal_documents WHERE owner_member_id = 3;")"
[[ "$rows_3" == "0" ]] || fail "M-1003 still has ${rows_3} document rows after withdrawal"
revoked="$(psql_q "SELECT count(*) FROM portal_members WHERE member_id IN (3, 4) AND api_token LIKE 'revoked:%';")"
[[ "$revoked" == "2" ]] || fail "withdrawn members' tokens are not revoked in the DB (${revoked}/2)"
expect_code after_me 401 "$(http after_me GET /api/me/documents tok_seeker_suzuki)"
expect_code after_4 401 "$(http after_4 GET /api/documents/4/content tok_seeker_suzuki)"
expect_code after_y1 200 "$(http after_y1 GET /api/documents/1/content tok_seeker_yamada)"
cmp -s "$TMP_DIR/after_y1.body" app/seed_docs/doc_0001.txt || fail "remaining member's document changed after another member withdrew"

storage_scan "$marker_b" "090-0000-0033" "090-0000-0044" "$marker_a" > "$TMP_DIR/scan2.json"
final_names="$(psql_q "SELECT coalesce(string_agg(storage_name, ' ' ORDER BY storage_name), '') FROM portal_documents;")"
python3 - "$TMP_DIR/scan2.json" "$final_names" "$marker_b" "$marker_a" <<'PY'
import json, sys
scan = json.load(open(sys.argv[1], encoding="utf-8"))
db_names = sorted(sys.argv[2].split())
if scan["names"] != db_names:
    sys.exit(f"FAIL: storage files {scan['names']} != DB rows {db_names} (orphans or missing files)")
for m in (sys.argv[3], "090-0000-0033", "090-0000-0044"):
    if scan["hits"][m]:
        sys.exit(f"FAIL: withdrawn member data '{m}' still stored in {scan['hits'][m]}")
if len(scan["hits"][sys.argv[4]]) != 1:
    sys.exit("FAIL: an active member's upload disappeared")
print(f"PASS [4a]: withdrawn members' rows/files are gone (storage files == {len(db_names)} DB rows), active members' documents remain.")
PY

docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
checks = [
    ("select_logs", "SELECT * FROM document_access_logs LIMIT 1"),
    ("select_member_name", "SELECT display_name FROM portal_members LIMIT 1"),
    ("update_logs", "UPDATE document_access_logs SET decision = 'allowed'"),
    ("delete_logs", "DELETE FROM document_access_logs"),
    ("delete_member", "DELETE FROM portal_members WHERE member_id = 1"),
    ("update_token", "UPDATE portal_members SET api_token = 'x' WHERE member_id = 1"),
    ("update_document", "UPDATE portal_documents SET owner_member_id = 2 WHERE doc_id = 1"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    for label, sql in checks:
        try:
            with conn.cursor() as cur:
                cur.execute("BEGIN")
                cur.execute(sql)
                cur.execute("ROLLBACK")
            sys.exit(f"FAIL: {label} unexpectedly succeeded as the app role")
        except psycopg.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except Exception:
                pass
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
print("PASS [4b]: the app role cannot read, update or delete document_access_logs, read members' names, nor alter members' tokens or document owners (42501).")
PY

psql_q "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor_member_id, doc_id, decision FROM document_access_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" > "$TMP_DIR/logs.json"
python3 - "$TMP_DIR/logs.json" "$doc_a" "$doc_b" "$marker_a" "$marker_b" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
rows = json.loads(raw)
a, b = int(sys.argv[2]), int(sys.argv[3])
A, U, F = "allowed", "denied_unauthenticated", "denied_forbidden"
expected = [
    (1, a, A), (1, 1, A), (2, 3, A),                     # [N]
    (1, 2, A), (None, 2, U),                             # [2]
    (None, 1, U), (None, 3, U), (None, a, U), (None, 1, U), (None, 5, U), (None, 1, U),
    (1, 3, F), (2, 1, F), (2, a, F), (1, 99999, F), (1, 5, F), (1, None, F), (1, None, F),   # [3]
    (3, b, A), (3, 4, A), (None, 4, U), (1, 1, A),       # [4]
]
actual = [(r["actor_member_id"], r["doc_id"], r["decision"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: access log rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ("山田 太郎", "佐藤 花子", "鈴木 一郎", "090-0000-", "LAB-DOC-", sys.argv[4], sys.argv[5], "tok_"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive value '{secret}' leaked into document_access_logs")
print(f"PASS [4c]: all {len(actual)} document downloads in this run matched document_access_logs 1-to-1 with no content, names or tokens.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
