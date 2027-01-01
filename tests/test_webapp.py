from __future__ import annotations

import hashlib
import hmac
import json
import time
from datetime import timedelta
from urllib.parse import urlencode

import httpx
import pytest
import pytest_asyncio
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from bot.config import settings
from bot.db.base import Base
from bot.db.repo import ExpenseRepo
from bot.keyboards.inline import build_dashboard_button, report_nav_kb
from bot.webapp.app import create_webapp, get_repo
from bot.webapp.auth import (
    create_dashboard_token,
    verify_dashboard_token,
    verify_telegram_init_data,
)


def _make_telegram_init_data(
    user_id: int = 1001,
    first_name: str = "Imran",
    bot_token: str = "123456:TEST_BOT_TOKEN",
    auth_date: int | None = None,
    start_param: str | None = None,
) -> str:
    user_json = json.dumps(
        {"id": user_id, "first_name": first_name, "username": "imran"},
        separators=(",", ":"),
    )
    params: dict[str, str] = {
        "auth_date": str(auth_date if auth_date is not None else int(time.time())),
        "query_id": "AAHdF6IQAAAAAN0XohDhrOrc",
        "user": user_json,
    }
    if start_param:
        params["start_param"] = start_param

    data_check_string = "\n".join(f"{k}={v}" for k, v in sorted(params.items()))
    secret_key = hmac.new(
        b"WebAppData", bot_token.encode("utf-8"), hashlib.sha256
    ).digest()
    sig = hmac.new(
        secret_key, data_check_string.encode("utf-8"), hashlib.sha256
    ).hexdigest()
    params["hash"] = sig
    return urlencode(params)


@pytest_asyncio.fixture
async def db_session():
    engine = create_async_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    session_maker = async_sessionmaker(engine, expire_on_commit=False)
    async with session_maker() as session:
        yield session

    await engine.dispose()


def test_verify_telegram_init_data():
    bot_token = "999999:SECRET_TEST_TOKEN"
    init_data = _make_telegram_init_data(
        user_id=4242, first_name="Aisha", bot_token=bot_token
    )
    parsed = verify_telegram_init_data(init_data, bot_token=bot_token)
    assert parsed is not None
    assert parsed["user_id"] == 4242
    assert parsed["display_name"] == "Aisha"

    # Wrong bot token should fail
    assert verify_telegram_init_data(init_data, bot_token="wrong:token") is None

    # Expired auth_date should fail
    old_init_data = _make_telegram_init_data(
        user_id=4242,
        bot_token=bot_token,
        auth_date=int(time.time()) - 90000,
    )
    assert (
        verify_telegram_init_data(
            old_init_data, bot_token=bot_token, max_age_seconds=3600
        )
        is None
    )


def test_dashboard_signed_tokens():
    secret = "test-signing-secret"
    token = create_dashboard_token(
        household_id=7,
        member_id=3,
        telegram_user_id=1001,
        secret=secret,
        ttl_seconds=300,
    )
    payload = verify_dashboard_token(token, secret=secret)
    assert payload is not None
    assert payload["hh"] == 7
    assert payload["mem"] == 3
    assert payload["uid"] == 1001

    # Tampered signature fails
    assert verify_dashboard_token(token + "0", secret=secret) is None

    # Expired token fails
    expired = create_dashboard_token(
        household_id=7, secret=secret, ttl_seconds=-10
    )
    assert verify_dashboard_token(expired, secret=secret) is None


def test_dashboard_keyboard_buttons():
    https_url = "https://demo.trycloudflare.com/?token=abc"
    btn_priv = build_dashboard_button(https_url, is_private_chat=True)
    assert btn_priv is not None
    assert btn_priv.web_app is not None
    assert btn_priv.web_app.url == https_url
    assert btn_priv.url is None

    # Group chats do not allow web_app buttons in inline keyboards; should fall back to url
    btn_grp = build_dashboard_button(https_url, is_private_chat=False)
    assert btn_grp is not None
    assert btn_grp.web_app is None
    assert btn_grp.url == https_url

    kb = report_nav_kb(2026, 10, dashboard_url=https_url, is_private_chat=True)
    assert len(kb.inline_keyboard) == 2
    assert kb.inline_keyboard[1][0].web_app.url == https_url


@pytest.mark.asyncio
async def test_webapp_api_full_flow(db_session, monkeypatch):
    monkeypatch.setattr(settings, "bot_token", "123456:TEST_BOT_TOKEN")
    monkeypatch.setattr(settings, "bot_passphrase", None)

    repo = ExpenseRepo(db_session)
    app = create_webapp()

    async def override_get_repo():
        yield repo

    app.dependency_overrides[get_repo] = override_get_repo

    transport = httpx.ASGITransport(app=app)
    async with httpx.AsyncClient(
        transport=transport, base_url="http://testserver"
    ) as client:
        # 1. Health & HTML index
        r_health = await client.get("/api/health")
        assert r_health.status_code == 200
        assert r_health.json()["status"] == "ok"

        r_html = await client.get("/")
        assert r_html.status_code == 200
        assert "Family Expense Live Dashboard" in r_html.text
        assert "AUTO_REFRESH_INTERVAL_MS = 60000" in r_html.text
        assert "isUserEditing()" in r_html.text
        assert 'rel="manifest" href="/manifest.webmanifest"' in r_html.text
        assert "openCategoryDetailModal(" in r_html.text
        assert 'id="modal-cat-detail"' in r_html.text
        assert 'id="btn-theme-toggle"' in r_html.text
        assert "toggleTheme()" in r_html.text
        assert '[data-theme="dark"]' in r_html.text

        r_manifest = await client.get("/manifest.webmanifest")
        assert r_manifest.status_code == 200
        assert r_manifest.json()["display"] == "standalone"

        r_sw = await client.get("/sw.js")
        assert r_sw.status_code == 200
        assert "Service-Worker-Allowed" in r_sw.headers

        r_icon = await client.get("/icons/icon-192.png")
        assert r_icon.status_code == 200
        assert r_icon.headers["content-type"] == "image/png"

        # 2. Authenticate with Telegram initData
        init_data = _make_telegram_init_data(
            user_id=777,
            first_name="Imran",
            bot_token="123456:TEST_BOT_TOKEN",
        )
        r_login = await client.post("/api/auth/login", json={"init_data": init_data})
        assert r_login.status_code == 200
        login_data = r_login.json()
        token = login_data["token"]
        assert login_data["household"]["invite_code"].startswith("FAM-")

        headers = {"Authorization": f"Bearer {token}"}

        # 3. Create expenses (quick_text and structured)
        r_exp1 = await client.post(
            "/api/expenses",
            headers=headers,
            json={"quick_text": "45.50 groceries Giant supermarket"},
        )
        assert r_exp1.status_code == 200
        exp1 = r_exp1.json()["expense"]
        assert exp1["amount"] == 45.50
        assert exp1["category_name"] == "groceries"
        assert exp1["effective_once_off"] is False

        r_exp2 = await client.post(
            "/api/expenses",
            headers=headers,
            json={"quick_text": "850 auto Maybank #recurring"},
        )
        assert r_exp2.status_code == 200
        exp2 = r_exp2.json()["expense"]
        assert exp2["amount"] == 850.0
        assert exp2["is_recurring"] is True
        assert exp2["effective_once_off"] is True

        # 4. Update household & category budgets
        r_bud = await client.put(
            "/api/budgets",
            headers=headers,
            json={
                "currency": "RM",
                "household_budget": 3500,
                "categories": [
                    {
                        "category_id": exp1["category_id"],
                        "monthly_budget": 600,
                    }
                ],
            },
        )
        assert r_bud.status_code == 200
        assert r_bud.json()["household_budget"] == 3500.0
        assert r_bud.json()["currency"] == "RM"

        # 5. Fetch live dashboard payload
        r_dash = await client.get("/api/dashboard", headers=headers)
        assert r_dash.status_code == 200
        dash = r_dash.json()
        assert dash["household"]["currency"] == "RM"
        assert dash["report"]["total_spent"] == 895.50
        assert dash["report"]["fixed_spent"] == 850.00
        assert dash["report"]["variable_spent"] == 45.50
        assert dash["report"]["tx_count"] == 2
        assert dash["recurring"]["count"] == 1
        assert dash["recurring"]["total_monthly"] == 850.00
        assert len(dash["daily_series"]) >= 28

        # 6. Edit an expense
        r_patch = await client.patch(
            f"/api/expenses/{exp1['id']}",
            headers=headers,
            json={"amount": 52.00, "description": "Giant hypermarket"},
        )
        assert r_patch.status_code == 200
        assert r_patch.json()["expense"]["amount"] == 52.00
        assert r_patch.json()["expense"]["description"] == "Giant hypermarket"

        # 7. Create a custom category
        r_cat = await client.post(
            "/api/categories",
            headers=headers,
            json={
                "name": "pets",
                "display_name": "🐶 Pets",
                "monthly_budget": 200,
                "is_fixed": False,
            },
        )
        assert r_cat.status_code == 200
        assert r_cat.json()["category"]["name"] == "pets"
        assert r_cat.json()["category"]["budget"] == 200.0

        # 8. Delete expense
        r_del = await client.delete(f"/api/expenses/{exp1['id']}", headers=headers)
        assert r_del.status_code == 200
        assert r_del.json()["deleted"] is True


@pytest.mark.asyncio
async def test_webapp_backdated_expense(db_session, monkeypatch):
    monkeypatch.setattr(settings, "bot_token", "123456:TEST_BOT_TOKEN")
    monkeypatch.setattr(settings, "bot_passphrase", None)

    repo = ExpenseRepo(db_session)
    app = create_webapp()

    async def override_get_repo():
        yield repo

    app.dependency_overrides[get_repo] = override_get_repo

    transport = httpx.ASGITransport(app=app)
    async with httpx.AsyncClient(
        transport=transport, base_url="http://testserver"
    ) as client:
        init_data = _make_telegram_init_data(
            user_id=999, first_name="Imran", bot_token="123456:TEST_BOT_TOKEN"
        )
        r_login = await client.post("/api/auth/login", json={"init_data": init_data})
        assert r_login.status_code == 200
        token = r_login.json()["token"]
        headers = {"Authorization": f"Bearer {token}"}

        today = settings.now().date()
        backdate = today - timedelta(days=3)

        # 1. No date supplied -> defaults to today
        r_default = await client.post(
            "/api/expenses",
            headers=headers,
            json={"amount": 10, "description": "no date"},
        )
        assert r_default.status_code == 200
        assert r_default.json()["expense"]["spent_date"] == today.isoformat()

        # 2. Explicit backdate is honoured
        r_back = await client.post(
            "/api/expenses",
            headers=headers,
            json={"amount": 20, "description": "backdated", "spent_date": backdate.isoformat()},
        )
        assert r_back.status_code == 200
        back_exp = r_back.json()["expense"]
        assert back_exp["spent_date"] == backdate.isoformat()

        # 3. Backdate also works with quick_text
        r_quick = await client.post(
            "/api/expenses",
            headers=headers,
            json={"quick_text": "15.50 groceries NTUC", "spent_date": backdate.isoformat()},
        )
        assert r_quick.status_code == 200
        assert r_quick.json()["expense"]["spent_date"] == backdate.isoformat()

        # 4. Editing the date moves the expense
        r_patch = await client.patch(
            f"/api/expenses/{back_exp['id']}",
            headers=headers,
            json={"spent_date": today.isoformat()},
        )
        assert r_patch.status_code == 200
        assert r_patch.json()["expense"]["spent_date"] == today.isoformat()

        # 5. Future dates are rejected
        r_future = await client.post(
            "/api/expenses",
            headers=headers,
            json={"amount": 5, "spent_date": (today + timedelta(days=1)).isoformat()},
        )
        assert r_future.status_code == 400

        # 6. Malformed dates are rejected
        r_bad = await client.post(
            "/api/expenses",
            headers=headers,
            json={"amount": 5, "spent_date": "18-10-2026"},
        )
        assert r_bad.status_code == 400

        # 7. Omitting spent_date on edit leaves the date untouched
        r_keep = await client.patch(
            f"/api/expenses/{back_exp['id']}",
            headers=headers,
            json={"amount": 21},
        )
        assert r_keep.status_code == 200
        assert r_keep.json()["expense"]["spent_date"] == today.isoformat()


@pytest.mark.asyncio
async def test_webapp_passphrase_unlock_flow(db_session, monkeypatch):
    monkeypatch.setattr(settings, "bot_token", "123456:TEST_BOT_TOKEN")
    monkeypatch.setattr(settings, "bot_passphrase", "family-pin-999")

    repo = ExpenseRepo(db_session)
    app = create_webapp()

    async def override_get_repo():
        yield repo

    app.dependency_overrides[get_repo] = override_get_repo

    transport = httpx.ASGITransport(app=app)
    async with httpx.AsyncClient(
        transport=transport, base_url="http://testserver"
    ) as client:
        init_data = _make_telegram_init_data(
            user_id=888,
            first_name="Sara",
            bot_token="123456:TEST_BOT_TOKEN",
        )
        # Without passphrase, should return 403 PASSPHRASE_REQUIRED
        r_locked = await client.post(
            "/api/auth/login", json={"init_data": init_data}
        )
        assert r_locked.status_code == 403
        assert r_locked.json()["detail"]["code"] == "PASSPHRASE_REQUIRED"

        # With correct passphrase, unlocks and returns token
        r_unlock = await client.post(
            "/api/auth/login",
            json={"init_data": init_data, "passphrase": "family-pin-999"},
        )
        assert r_unlock.status_code == 200
        token = r_unlock.json()["token"]

        # Subsequent requests with initData header now succeed directly
        r_dash = await client.get(
            "/api/dashboard", headers={"X-Telegram-Init-Data": init_data}
        )
        assert r_dash.status_code == 200
        assert r_dash.json()["current_member"]["display_name"] == "Sara"
        assert token


@pytest.mark.asyncio
async def test_multi_member_profile_isolation_and_selection(db_session, monkeypatch):
    monkeypatch.setattr(settings, "bot_token", "123456:TEST_BOT_TOKEN")
    monkeypatch.setattr(settings, "bot_passphrase", "family-pin-123")

    repo = ExpenseRepo(db_session)
    # Create a two-member household: Imran (creator) + Aisha (family member)
    hh, imran, _ = await repo.ensure_context(
        telegram_user_id=1001,
        display_name="Imran",
        chat_id=1001,
        chat_type="private",
    )
    await repo.join_household_by_code(
        telegram_user_id=2002,
        display_name="Aisha",
        invite_code=hh.invite_code,
    )
    aisha = await repo.get_member_by_telegram_id(2002)
    assert aisha is not None
    await repo.authorize_user(1001, settings.passphrase_hash)
    await repo.authorize_user(2002, settings.passphrase_hash)

    app = create_webapp()

    async def override_get_repo():
        yield repo

    app.dependency_overrides[get_repo] = override_get_repo

    transport = httpx.ASGITransport(app=app)
    async with httpx.AsyncClient(
        transport=transport, base_url="http://testserver"
    ) as client:
        # 1. Even if Aisha sends Imran's Bearer token alongside her Telegram initData,
        #    her verified Telegram initData must win so records are under Aisha's name.
        imran_token = create_dashboard_token(
            household_id=hh.id,
            member_id=imran.id,
            telegram_user_id=imran.telegram_user_id,
        )
        aisha_init_data = _make_telegram_init_data(
            user_id=2002,
            first_name="Aisha",
            bot_token="123456:TEST_BOT_TOKEN",
        )
        r_dash_tg = await client.get(
            "/api/dashboard",
            headers={
                "Authorization": f"Bearer {imran_token}",
                "X-Telegram-Init-Data": aisha_init_data,
            },
        )
        assert r_dash_tg.status_code == 200
        assert r_dash_tg.json()["current_member"]["id"] == aisha.id
        assert r_dash_tg.json()["current_member"]["display_name"] == "Aisha"

        # 2. Browser login via Invite Code + Passphrase on a multi-member household
        #    must NOT silently log into Imran (members[0]); it must request selection.
        r_login = await client.post(
            "/api/auth/login",
            json={"invite_code": hh.invite_code, "passphrase": "family-pin-123"},
        )
        assert r_login.status_code == 200
        login_data = r_login.json()
        assert login_data["needs_member_selection"] is True
        assert login_data["member"] is None
        shared_token = login_data["token"]

        # Dashboard with unselected household token reports needs_member_selection
        r_dash_unselected = await client.get(
            "/api/dashboard",
            headers={"Authorization": f"Bearer {shared_token}"},
        )
        assert r_dash_unselected.status_code == 200
        assert r_dash_unselected.json()["needs_member_selection"] is True
        assert r_dash_unselected.json()["current_member"]["id"] is None

        # Logging an expense without selecting a profile is rejected instead of
        # silently attributing to Imran (members[0])
        r_exp_fail = await client.post(
            "/api/expenses",
            headers={"Authorization": f"Bearer {shared_token}"},
            json={"amount": 15.0, "description": "Coffee"},
        )
        assert r_exp_fail.status_code == 400

        # 3. Family member selects their own profile (Aisha) via /api/auth/select-member
        r_sel = await client.post(
            "/api/auth/select-member",
            headers={"Authorization": f"Bearer {shared_token}"},
            json={"member_id": aisha.id},
        )
        assert r_sel.status_code == 200
        aisha_browser_token = r_sel.json()["token"]
        assert r_sel.json()["member"]["display_name"] == "Aisha"

        # Now logging an expense records it under Aisha's name
        r_exp_ok = await client.post(
            "/api/expenses",
            headers={"Authorization": f"Bearer {aisha_browser_token}"},
            json={"amount": 22.50, "description": "Groceries"},
        )
        assert r_exp_ok.status_code == 200
        assert r_exp_ok.json()["expense"]["member_id"] == aisha.id
        assert r_exp_ok.json()["expense"]["member_name"] == "Aisha"

        # 4. Group-chat household-scoped token (mem=None, uid=None) also requires
        #    profile selection rather than logging into Imran's profile
        group_token = create_dashboard_token(
            household_id=hh.id,
            member_id=None,
            telegram_user_id=None,
        )
        r_group_dash = await client.get(
            "/api/dashboard",
            headers={"Authorization": f"Bearer {group_token}"},
        )
        assert r_group_dash.status_code == 200
        assert r_group_dash.json()["needs_member_selection"] is True
        assert r_group_dash.json()["current_member"]["id"] is None


