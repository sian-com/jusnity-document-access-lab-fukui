"""教材用の架空就職支援ポータル（多層修正済み構成: solution）。

実在のサービス・システムの再現ではありません。公表された構造上の要因を、
自作の小さなアプリの中だけで教材として再現し、修正しています。
"""
import html
import os
import pathlib
import re
import secrets
import shutil
from contextlib import asynccontextmanager
from typing import Optional

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse, PlainTextResponse, Response

DATABASE_URL = os.environ["DATABASE_URL"]
# 層1（保存場所）：書類は Web 公開領域の外にある非公開ボリュームへ保存する。
# このボリュームは api コンテナだけがマウントし、ゲートウェイからは見えない。
DOC_STORAGE_DIR = pathlib.Path(os.environ.get("DOC_STORAGE_DIR", "/srv/portal_private/documents"))
SEED_DIR = pathlib.Path(__file__).resolve().parent / "seed_docs"
# サイトマップと robots.txt の絶対 URL は設定値から作る（要求の Host ヘッダーをそのまま使うと、
# 偽の Host を送られたときに他所の URL が載り、キャッシュ汚染の入り口になり得るため）
PUBLIC_BASE_URL = os.environ.get("PUBLIC_BASE_URL", "http://127.0.0.1:20780").rstrip("/")

SERVICE_ID = "jusnity-document-portal-lab"
VARIANT = "hardened-solution"
ALLOWED_KINDS = {"resume": "履歴書", "career": "職務経歴書"}
MAX_UPLOAD_BYTES = 64 * 1024
STORAGE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
DOC_ID_RE = re.compile(r"^[0-9]{1,10}$")
DOC_ID_MAX = 2147483647

JOBS = {
    1: {"title": "生産管理スタッフ", "company": "架空サンプル製作所", "area": "サンプル県みほん市"},
    2: {"title": "医療事務", "company": "架空サンプル医院", "area": "サンプル県ためし町"},
    3: {"title": "ルート営業", "company": "架空サンプル商会", "area": "サンプル県れい市"},
}
# 層2（発見経路）：サイトマップに載せるのは公開ページだけ（ファイルシステムを列挙しない）
PUBLIC_PAGES = ["/"] + [f"/jobs/{jid}" for jid in JOBS]

# 層2（発見経路）：書類や API の応答を検索エンジン・中間キャッシュに残させない（補助。アクセス制御の代わりではない）
NO_INDEX_HEADERS = {
    "X-Robots-Tag": "noindex, nofollow, noarchive",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
}


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def storage_path(storage_name: str) -> pathlib.Path:
    if not STORAGE_NAME_RE.fullmatch(storage_name):
        raise ValueError("invalid storage name")
    return DOC_STORAGE_DIR / storage_name


def parse_doc_id(raw: str) -> Optional[int]:
    """書類IDとして解釈できない値（数字以外・範囲外）は None にする（拒否として記録するため、422 で門前払いしない）。"""
    if not DOC_ID_RE.fullmatch(raw):
        return None
    value = int(raw)
    return value if 1 <= value <= DOC_ID_MAX else None


def purge_withdrawn_documents() -> None:
    """層4（運用）：退会済み会員の書類（DB の行と本体ファイル）を削除し、会員の氏名も消す。
    会員の行を更新すると、DB のトリガーがログイン用トークンを使えない値に置き換える。"""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT d.doc_id, d.storage_name
            FROM portal_documents d
            JOIN portal_members m ON m.member_id = d.owner_member_id
            WHERE m.member_status <> 'active'
            """
        )
        rows = cur.fetchall()
        if rows:
            cur.execute("DELETE FROM portal_documents WHERE doc_id = ANY(%s)", ([r["doc_id"] for r in rows],))
        cur.execute("UPDATE portal_members SET display_name = '（退会済み）' WHERE member_status <> 'active'")
    for r in rows:
        storage_path(r["storage_name"]).unlink(missing_ok=True)


def sweep_orphan_files() -> None:
    """層4（運用）：DB に行が無い書類ファイル（削除漏れ）を保存先に残さない。"""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT storage_name FROM portal_documents")
        known = {r["storage_name"] for r in cur.fetchall()}
    for p in DOC_STORAGE_DIR.iterdir():
        if p.is_file() and p.name not in known:
            p.unlink(missing_ok=True)


def materialize_seed_files() -> None:
    """過去にアップロードされた書類（教材用の初期データ）を非公開の保存先へ置く。"""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT doc_id, storage_name FROM portal_documents ORDER BY doc_id")
        rows = cur.fetchall()
    for r in rows:
        src = SEED_DIR / f"doc_{r['doc_id']:04d}.txt"
        dst = storage_path(r["storage_name"])
        if src.exists() and not dst.exists():
            shutil.copyfile(src, dst)
            os.chmod(dst, 0o600)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    DOC_STORAGE_DIR.mkdir(parents=True, exist_ok=True)
    purge_withdrawn_documents()
    sweep_orphan_files()
    materialize_seed_files()
    yield


app = FastAPI(title="Demo Job Portal", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


@app.middleware("http")
async def api_no_index(request: Request, call_next):
    response = await call_next(request)
    if request.url.path.startswith("/api/"):
        for k, v in NO_INDEX_HEADERS.items():
            response.headers[k] = v
    return response


def find_member(authorization: Optional[str]) -> Optional[dict]:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization.removeprefix("Bearer ").strip()
    if not token:
        return None
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT member_id, member_code FROM portal_members WHERE api_token = %s AND member_status = 'active'",
            (token,),
        )
        return cur.fetchone()


def authenticate_member(authorization: Optional[str]) -> dict:
    member = find_member(authorization)
    if not member:
        raise HTTPException(status_code=401, detail="authentication_required")
    return member


def record_access(actor_member_id: Optional[int], doc_id: int, decision: str) -> None:
    """層4（記録）：書類取得の許可・拒否を記録する（本文・氏名・トークンは書かない）。失敗したら取得自体を失敗させる。"""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "INSERT INTO document_access_logs (actor_member_id, doc_id, decision) VALUES (%s, %s, %s)",
            (actor_member_id, doc_id, decision),
        )


def page(title: str, body: str) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        f"<title>{html.escape(title)}（デモ）</title>"
        "<link rel='sitemap' type='application/xml' href='/sitemap.xml'></head>"
        f"<body>{body}</body></html>"
    )


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM portal_documents")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "documents_seeded": cnt}


@app.get("/", response_class=HTMLResponse)
def top_page():
    items = "".join(
        f"<li><a href='/jobs/{jid}'>{html.escape(j['title'])}（{html.escape(j['company'])}）</a></li>"
        for jid, j in JOBS.items()
    )
    return page("架空就職支援ポータル", f"<h1>架空就職支援ポータル</h1><h2>新着の求人</h2><ul>{items}</ul>")


@app.get("/jobs/{job_id}", response_class=HTMLResponse)
def job_page(job_id: int):
    j = JOBS.get(job_id)
    if not j:
        raise HTTPException(status_code=404, detail="job_not_found")
    return page(
        j["title"],
        f"<h1>{html.escape(j['title'])}</h1><p>{html.escape(j['company'])}／{html.escape(j['area'])}</p>"
        "<p><a href='/'>トップへ戻る</a></p>",
    )


@app.get("/robots.txt", response_class=PlainTextResponse)
def robots():
    # 層2（発見経路）：書類 API と旧公開パスをクロール対象から外す（補助。アクセス制御の代わりではない）
    base = PUBLIC_BASE_URL
    return PlainTextResponse(
        f"User-agent: *\nDisallow: /api/\nDisallow: /uploads/\nSitemap: {base}/sitemap.xml\n"
    )


@app.get("/sitemap.xml")
def sitemap():
    base = PUBLIC_BASE_URL
    locs = "".join(f"<url><loc>{html.escape(base + p)}</loc></url>" for p in PUBLIC_PAGES)
    xml = (
        "<?xml version='1.0' encoding='UTF-8'?>"
        f"<urlset xmlns='http://www.sitemaps.org/schemas/sitemap/0.9'>{locs}</urlset>"
    )
    return Response(content=xml, media_type="application/xml")


@app.post("/api/documents", status_code=201)
async def upload_document(
    request: Request,
    authorization: Optional[str] = Header(default=None),
    x_document_kind: Optional[str] = Header(default=None),
):
    member = authenticate_member(authorization)
    kind = x_document_kind or ""
    if kind not in ALLOWED_KINDS:
        raise HTTPException(status_code=400, detail="invalid_document_kind")
    body = await request.body()
    if not body or len(body) > MAX_UPLOAD_BYTES:
        raise HTTPException(status_code=400, detail="invalid_document_size")
    try:
        body.decode("utf-8")
    except UnicodeDecodeError:
        raise HTTPException(status_code=400, detail="text_utf8_only")

    # 保存名は会員番号・氏名を含まない乱数にする（推測しにくくする補助。認可の代わりではない）
    storage_name = f"{secrets.token_hex(16)}.txt"
    path = storage_path(storage_name)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as fh:
        fh.write(body)
    try:
        with get_conn() as conn, conn.cursor() as cur:
            # 層4（運用）：同時に退会が進んでいても書類が残らないよう、会員の行を共有ロックして有効か確かめてから登録する
            # （退会処理は会員の行を更新してから書類を消すので、どちらかが必ずもう一方を待つ）
            cur.execute(
                "SELECT member_id FROM portal_members WHERE member_id = %s AND member_status = 'active' FOR SHARE",
                (member["member_id"],),
            )
            if not cur.fetchone():
                raise HTTPException(status_code=401, detail="authentication_required")
            cur.execute(
                "INSERT INTO portal_documents (owner_member_id, doc_kind, original_name, storage_name) "
                "VALUES (%s, %s, %s, %s) RETURNING doc_id",
                (member["member_id"], kind, f"{kind}.txt", storage_name),
            )
            doc_id = cur.fetchone()["doc_id"]
    except Exception:
        path.unlink(missing_ok=True)
        raise
    # 公開領域の URL は返さない。取得は認可付きの API からだけ
    return {"doc_id": doc_id, "download_path": f"/api/documents/{doc_id}/content"}


@app.get("/api/me/documents")
def my_documents(authorization: Optional[str] = Header(default=None)):
    member = authenticate_member(authorization)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT doc_id, doc_kind, original_name FROM portal_documents WHERE owner_member_id = %s ORDER BY doc_id",
            (member["member_id"],),
        )
        rows = cur.fetchall()
    return {
        "member_code": member["member_code"],
        "documents": [
            {"doc_id": r["doc_id"], "doc_kind": r["doc_kind"], "original_name": r["original_name"],
             "download_path": f"/api/documents/{r['doc_id']}/content"}
            for r in rows
        ],
    }


@app.get("/api/documents/{doc_id}/content")
def document_content(
    doc_id: str,
    authorization: Optional[str] = Header(default=None),
):
    # 書類IDとして解釈できない要求も、存在しない書類と同じ扱いで拒否して記録する（doc_id は NULL）
    doc_id = parse_doc_id(doc_id)
    # 層3（認可）：ログインしているかを確かめ、さらにその書類の持ち主かを毎回確かめる
    member = find_member(authorization)
    if not member:
        record_access(None, doc_id, "denied_unauthenticated")
        return JSONResponse(status_code=401, content={"detail": "authentication_required"})
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT storage_name FROM portal_documents WHERE doc_id = %s AND owner_member_id = %s",
            (doc_id, member["member_id"]),
        )
        row = cur.fetchone()
    if not row:
        # 存在しない書類と他人の書類を同じ応答にして、書類 ID の有無を推測させない
        record_access(member["member_id"], doc_id, "denied_forbidden")
        return JSONResponse(status_code=404, content={"detail": "document_not_found"})
    path = storage_path(row["storage_name"])
    if not path.is_file():
        record_access(member["member_id"], doc_id, "not_found")
        return JSONResponse(status_code=404, content={"detail": "document_not_found"})
    text = path.read_text(encoding="utf-8")
    record_access(member["member_id"], doc_id, "allowed")
    return PlainTextResponse(
        text,
        headers={"Content-Disposition": f"attachment; filename=\"document_{doc_id}.txt\""},
    )


@app.post("/api/account/withdraw")
def withdraw(authorization: Optional[str] = Header(default=None)):
    member = authenticate_member(authorization)
    # 層4（運用）：退会時に書類の行と本体ファイルを消し、会員の氏名も残さない（トークンは DB のトリガーが無効にする）。
    # 先に会員の行を更新して行ロックを取り、同時に進むアップロードを待たせてから書類を消す
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "UPDATE portal_members SET member_status = 'withdrawn', withdrawn_at = NOW(), "
            "display_name = '（退会済み）' WHERE member_id = %s",
            (member["member_id"],),
        )
        cur.execute(
            "DELETE FROM portal_documents WHERE owner_member_id = %s RETURNING storage_name",
            (member["member_id"],),
        )
        names = [r["storage_name"] for r in cur.fetchall()]
    for name in names:
        storage_path(name).unlink(missing_ok=True)
    return {"status": "withdrawn", "deleted_documents": len(names)}
