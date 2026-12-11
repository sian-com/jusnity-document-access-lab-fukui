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

# 取得した本文をファイルに保存してから調べる（パイプで grep -q すると pipefail で偽の失敗になり得るため）
fetch_has() {
  local url="$1" needle="$2" out="$TMP_DIR/fetch_has.txt" code
  code="$(curl -s -o "$out" -w '%{http_code}' -m 5 "$url")"
  [[ "$code" == "200" ]] && grep -qF -- "$needle" "$out"
}

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_job_portal -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="'"${SERVICE_ID}"'" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service may be using the port)" >&2
  exit 1
fi

suzuki_status="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_seeker_suzuki" "${BASE_URL}/api/me/documents")"
if [[ "$suzuki_status" != "200" ]]; then
  echo "ERROR: member M-1003 is not active (HTTP ${suzuki_status}). Run 'docker compose down -v && docker compose up -d --build' for a fresh stack." >&2
  exit 1
fi
pre_logs="$(psql_q "SELECT count(*) FROM document_access_logs;")"
[[ "$pre_logs" =~ ^[0-9]+$ ]] || fail "could not read document_access_logs count (got '${pre_logs}')"

echo "=== [1] Storage layer: uploaded documents sit in the public web root and are served without login ==="
code="$(curl -s -o "$TMP_DIR/direct.txt" -w '%{http_code}' -m 5 "${BASE_URL}/uploads/M-1001_career.txt")"
[[ "$code" == "200" ]] || fail "expected /uploads/M-1001_career.txt to return 200 on vulnerable main, got ${code}"
grep -q "090-0000-0011" "$TMP_DIR/direct.txt" || fail "direct URL body did not contain the fictional phone number"
grep -q "LAB-DOC-0002" "$TMP_DIR/direct.txt" || fail "direct URL body did not contain LAB-DOC-0002"
docker compose exec -T gateway test -f /srv/portal_public/uploads/M-1001_career.txt \
  || fail "expected the document file to be visible inside the gateway container"

# 新しくアップロードした書類も、返ってきた公開 URL でログインなしに読める
up_marker="LAB-UPLOAD-REPRO-$(date +%s)-$$"
printf '【架空書類・教材用】追加の職務経歴書\n氏名: 佐藤 花子\n%s\n' "$up_marker" > "$TMP_DIR/upload.txt"
code="$(curl -s -o "$TMP_DIR/upload.json" -w '%{http_code}' -m 5 -X POST \
  -H "Authorization: Bearer tok_seeker_sato" -H "X-Document-Kind: career" \
  -H "Content-Type: text/plain; charset=utf-8" --data-binary @"$TMP_DIR/upload.txt" "${BASE_URL}/api/documents")"
[[ "$code" == "201" ]] || fail "upload expected 201, got ${code}"
up_url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["url"])' "$TMP_DIR/upload.json")"
[[ "$up_url" == /uploads/M-1002_career_* ]] || fail "expected a predictable public URL, got '${up_url}'"
fetch_has "${BASE_URL}${up_url}" "$up_marker" || fail "uploaded document was not readable at ${up_url}"
echo "REPRODUCED [1]: /uploads/M-1001_career.txt and the new upload ${up_url} are readable without login."

echo "=== [2] Discovery layer: a crawler starting from / finds the documents (sitemap + directory listing) ==="
python3 - "$BASE_URL" <<'PY'
import re, sys, urllib.error, urllib.parse, urllib.request

base = sys.argv[1]
seen, queue, found = set(), ["/", "/robots.txt", "/sitemap.xml"], {}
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
    for m in re.findall(r"LAB-DOC-\d{4}", body):
        found.setdefault(m, path)
    for groups in link_re.findall(body):
        raw = next((g for g in groups if g), "")
        u = urllib.parse.urljoin(base + path, raw)
        pu = urllib.parse.urlsplit(u)
        if pu.scheme in ("http", "https") and pu.path and not pu.path.startswith("/api/"):
            nxt = pu.path + (("?" + pu.query) if pu.query else "")
            if nxt not in seen:
                queue.append(nxt)
need = {"LAB-DOC-0001", "LAB-DOC-0002", "LAB-DOC-0003", "LAB-DOC-0004", "LAB-DOC-0005"}
if not need <= set(found):
    sys.exit(f"FAIL: crawler expected to find {sorted(need)}, found {sorted(found)}")
print(f"REPRODUCED [2a]: crawler reached {len(found)} documents from public links: {sorted(found.items())}")
PY
fetch_has "${BASE_URL}/uploads/" "Index of /uploads/" || fail "expected nginx autoindex listing at /uploads/"
curl -fsS -m 5 "${BASE_URL}/robots.txt" > "$TMP_DIR/robots.txt"
if grep -qi '^Disallow:' "$TMP_DIR/robots.txt"; then fail "robots.txt unexpectedly contains Disallow on vulnerable main"; fi
curl -fsS -m 5 -D "$TMP_DIR/content_hdr.txt" -o /dev/null "${BASE_URL}/api/documents/1/content"
if grep -qi '^x-robots-tag:' "$TMP_DIR/content_hdr.txt"; then fail "unexpected X-Robots-Tag on vulnerable main"; fi
echo "REPRODUCED [2b]: /uploads/ shows a directory listing, robots.txt has no Disallow, document responses have no X-Robots-Tag."

echo "=== [3] Authorization layer: the document API returns another member's file without login or ownership check ==="
code="$(curl -s -o "$TMP_DIR/noauth.txt" -w '%{http_code}' -m 5 "${BASE_URL}/api/documents/3/content")"
[[ "$code" == "200" ]] && grep -q "090-0000-0022" "$TMP_DIR/noauth.txt" || fail "expected unauthenticated read of doc 3 to succeed (got ${code})"
code="$(curl -s -o "$TMP_DIR/other.txt" -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_seeker_yamada" "${BASE_URL}/api/documents/3/content")"
[[ "$code" == "200" ]] && grep -q "090-0000-0022" "$TMP_DIR/other.txt" || fail "expected member M-1001 to read M-1002's doc 3 (got ${code})"
echo "REPRODUCED [3]: doc 3 (owner M-1002) was read without login and by another member (M-1001)."

echo "=== [4] Operations layer: withdrawn members' documents remain and document reads are not logged ==="
withdrawn_rows="$(psql_q "SELECT count(*) FROM portal_documents d JOIN portal_members m ON m.member_id = d.owner_member_id WHERE m.member_status <> 'active';")"
[[ "$withdrawn_rows" == "1" ]] || fail "expected 1 document row of the withdrawn member M-1004, got '${withdrawn_rows}'"
fetch_has "${BASE_URL}/uploads/M-1004_career.txt" "090-0000-0044" \
  || fail "expected the withdrawn member's document to be still readable"

code="$(curl -s -o "$TMP_DIR/withdraw.json" -w '%{http_code}' -m 5 -X POST -H "Authorization: Bearer tok_seeker_suzuki" "${BASE_URL}/api/account/withdraw")"
[[ "$code" == "200" ]] || fail "withdraw expected 200, got ${code}"
left_rows="$(psql_q "SELECT count(*) FROM portal_documents WHERE owner_member_id = 3;")"
[[ "$left_rows" == "1" ]] || fail "expected M-1003's document row to remain after withdrawal, got '${left_rows}'"
fetch_has "${BASE_URL}/uploads/M-1003_career.txt" "090-0000-0033" \
  || fail "expected M-1003's document file to remain readable after withdrawal"

post_logs="$(psql_q "SELECT count(*) FROM document_access_logs;")"
[[ "$post_logs" == "$pre_logs" ]] || fail "expected 0 new document_access_logs rows on vulnerable main (pre=${pre_logs}, post=${post_logs})"
echo "REPRODUCED [4]: withdrawn members' documents stay (rows + files) and 0 access-log rows were written for all document reads."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
