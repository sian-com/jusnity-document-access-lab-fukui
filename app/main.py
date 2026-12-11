"""教材用の架空就職支援ポータル（脆弱性のある構成: main）。

実在のサービス・システムの再現ではありません。公表された構造上の要因を、
自作の小さなアプリの中だけで教材として再現しています。
"""
import html
import os
import pathlib
import shutil
from contextlib import asynccontextmanager
from typing import Optional

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, PlainTextResponse, Response

DATABASE_URL = os.environ["DATABASE_URL"]
# 公開領域（ゲートウェイが静的配信するディレクトリ）
PUBLIC_ROOT = pathlib.Path(os.environ.get("PUBLIC_ROOT", "/srv/portal_public"))
# 設定漏れ：書類の保存先が公開領域の中（PUBLIC_ROOT/uploads）になっている
DOC_STORAGE_DIR = pathlib.Path(os.environ.get("DOC_STORAGE_DIR", "/srv/portal_public/uploads"))
SEED_DIR = pathlib.Path(__file__).resolve().parent / "seed_docs"

SERVICE_ID = "jusnity-document-portal-lab"
VARIANT = "vulnerable-main"
ALLOWED_KINDS = {"resume": "履歴書", "career": "職務経歴書"}
MAX_UPLOAD_BYTES = 64 * 1024

JOBS = {
    1: {"title": "生産管理スタッフ", "company": "架空サンプル製作所", "area": "サンプル県みほん市"},
    2: {"title": "医療事務", "company": "架空サンプル医院", "area": "サンプル県ためし町"},
    3: {"title": "ルート営業", "company": "架空サンプル商会", "area": "サンプル県れい市"},
}


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def materialize_seed_files() -> None:
    """過去にアップロードされた書類（教材用の初期データ）を保存先へ置く。"""
    DOC_STORAGE_DIR.mkdir(parents=True, exist_ok=True)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT doc_id, storage_name FROM portal_documents ORDER BY doc_id")
        rows = cur.fetchall()
    for r in rows:
        src = SEED_DIR / f"doc_{r['doc_id']:04d}.txt"
        dst = DOC_STORAGE_DIR / r["storage_name"]
        if src.exists() and not dst.exists():
            shutil.copyfile(src, dst)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    materialize_seed_files()
    yield


app = FastAPI(title="Demo Job Portal", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


def authenticate_member(authorization: Optional[str]) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization.removeprefix("Bearer ").strip()
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT member_id, member_code, display_name FROM portal_members "
            "WHERE api_token = %s AND member_status = 'active'",
            (token,),
        )
        member = cur.fetchone()
    if not member:
        raise HTTPException(status_code=401, detail="authentication_required")
    return member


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
def robots(request: Request):
    # 検索除外の設定なし：すべてのパスのクロールを許可している
    base = str(request.base_url).rstrip("/")
    return PlainTextResponse(f"User-agent: *\nAllow: /\nSitemap: {base}/sitemap.xml\n")


@app.get("/sitemap.xml")
def sitemap(request: Request):
    # 設定漏れ：サイトマップ生成が公開領域のファイルを丸ごと列挙し、
    # アップロードされた書類の URL まで検索エンジン向けに載せている
    base = str(request.base_url).rstrip("/")
    paths = ["/"] + [f"/jobs/{jid}" for jid in JOBS]
    if PUBLIC_ROOT.exists():
        for p in sorted(PUBLIC_ROOT.rglob("*")):
            if p.is_file():
                paths.append("/" + p.relative_to(PUBLIC_ROOT).as_posix())
    locs = "".join(f"<url><loc>{html.escape(base + p)}</loc></url>" for p in paths)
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

    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT count(*) AS cnt FROM portal_documents WHERE owner_member_id = %s AND doc_kind = %s",
            (member["member_id"], kind),
        )
        seq = cur.fetchone()["cnt"] + 1
        # 推測しやすい保存名（会員番号_種類_連番.txt）
        storage_name = f"{member['member_code']}_{kind}_{seq}.txt"
        DOC_STORAGE_DIR.mkdir(parents=True, exist_ok=True)
        (DOC_STORAGE_DIR / storage_name).write_bytes(body)
        cur.execute(
            "INSERT INTO portal_documents (owner_member_id, doc_kind, original_name, storage_name) "
            "VALUES (%s, %s, %s, %s) RETURNING doc_id",
            (member["member_id"], kind, f"{kind}.txt", storage_name),
        )
        doc_id = cur.fetchone()["doc_id"]
    # 公開領域の直接 URL をそのまま返している
    return {"doc_id": doc_id, "storage_name": storage_name, "url": f"/uploads/{storage_name}"}


@app.get("/api/me/documents")
def my_documents(authorization: Optional[str] = Header(default=None)):
    member = authenticate_member(authorization)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT doc_id, doc_kind, original_name, storage_name FROM portal_documents "
            "WHERE owner_member_id = %s ORDER BY doc_id",
            (member["member_id"],),
        )
        rows = cur.fetchall()
    return {
        "member_code": member["member_code"],
        "documents": [
            {"doc_id": r["doc_id"], "doc_kind": r["doc_kind"], "original_name": r["original_name"],
             "url": f"/uploads/{r['storage_name']}"}
            for r in rows
        ],
    }


@app.get("/api/documents/{doc_id}/content")
def document_content(doc_id: int):
    # 認可の欠落：ログインしているか、書類の持ち主かを確かめずに本体を返している。
    # 閲覧の記録（document_access_logs）も残していない。
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT storage_name FROM portal_documents WHERE doc_id = %s", (doc_id,))
        row = cur.fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="document_not_found")
    path = DOC_STORAGE_DIR / row["storage_name"]
    if not path.is_file():
        raise HTTPException(status_code=404, detail="document_not_found")
    return PlainTextResponse(path.read_text(encoding="utf-8"))


@app.post("/api/account/withdraw")
def withdraw(authorization: Optional[str] = Header(default=None)):
    member = authenticate_member(authorization)
    # 運用の抜け：会員の状態を「退会」にするだけで、アップロード済みの書類（DB の行と本体ファイル）を残している
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "UPDATE portal_members SET member_status = 'withdrawn', withdrawn_at = NOW() WHERE member_id = %s",
            (member["member_id"],),
        )
    return {"status": "withdrawn", "deleted_documents": 0}
