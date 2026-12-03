"""B2 HTTP surface: POST /v1/billing/transactions (authenticated) and POST /v1/billing/apple-notifications (public, signature
only), driven with the REAL verifier against a minted test chain. No Apple network, no AWS."""
from __future__ import annotations

import sys
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "packages" / "billing" / "tests"))
import apple_fixtures as fx  # noqa: E402

from app.main import create_app  # noqa: E402
from billing import BillingLedger  # noqa: E402
from billing.apple import SANDBOX, AppleBilling, AppStoreVerifier  # noqa: E402
from billing.fakes import FakeDDB  # noqa: E402
from tests.test_billing_gate import FakeIdentity, FakeVerifier, _auth  # noqa: E402

T0 = 1_800_000_000
MS = 1000


@pytest.fixture()
def rig(tmp_path, monkeypatch):
    monkeypatch.setenv("STORY_ENVIRONMENT", "beta")
    monkeypatch.delenv("STORY_BILLING_MODE", raising=False)       # billing OFF: Apple endpoints must still work
    chain = fx.make_chain()
    ledger = BillingLedger(ddb=FakeDDB(), table="t", clock=lambda: T0)
    verifier = AppStoreVerifier((SANDBOX,), roots_dir=fx.write_root(chain, tmp_path / "roots"), online_checks=False)
    app = create_app()
    app.state._jwt_verifier_override = FakeVerifier()
    app.state._identity_store_override = FakeIdentity()
    app.state._apple_billing_override = AppleBilling(ledger, verifier, environments=(SANDBOX,), clock=lambda: T0)

    class R:
        pass
    r = R()
    r.c, r.chain, r.ledger = TestClient(app), chain, ledger
    r.token = lambda sub: ledger.get_or_create_apple_account_token(f"story-{sub}")
    r.txn = lambda tok, **kw: fx.sign(chain, fx.txn_payload(token=tok, purchase_ms=T0 * MS, expires_ms=(T0 + 30 * 86400) * MS,
                                                            signed_ms=T0 * MS, **kw))
    return r


def post_txn(rig, sub, signed):
    return rig.c.post("/v1/billing/transactions", headers=_auth(sub), json={"signed_transaction": signed})


def test_transactions_requires_authentication(rig):
    assert rig.c.post("/v1/billing/transactions", json={"signed_transaction": "x"}).status_code == 401


def test_purchase_grants_plus_even_while_billing_mode_is_off(rig):
    r = post_txn(rig, "u1", rig.txn(rig.token("u1")))
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["result"] == "applied" and body["entitlement"]["plan"] == "plus" and body["entitlement"]["status"] == "plus_active"
    # live ledger, not the shadow one
    assert rig.ledger.get_entitlement("story-u1").plan == "plus"


def test_purchase_response_has_the_full_entitlement_payload_shape(rig):
    """Regression: the bare ledger view lacked billing_mode/enforced, so the app's decode of the purchase response failed."""
    body = post_txn(rig, "u1", rig.txn(rig.token("u1"))).json()
    get = rig.c.get("/v1/billing/entitlement", headers=_auth("u1")).json()
    assert set(get) <= set(body["entitlement"])
    for k in ("billing_mode", "enforced", "offer", "apple_app_account_token", "plan", "status"):
        assert k in body["entitlement"]
    assert body["entitlement"]["plan"] == "plus"


@pytest.mark.parametrize("signed,status,code", [
    ("", 422, None),
    ("eyJhbGciOiJub25lIn0.e30.", 422, "invalid_signed_data"),
])
def test_garbage_transaction_is_rejected(rig, signed, status, code):
    r = post_txn(rig, "u1", signed)
    assert r.status_code == status
    if code:
        assert r.json()["error"] == code


def test_client_supplied_plan_price_or_expiry_is_ignored(rig):
    r = rig.c.post("/v1/billing/transactions", headers=_auth("u1"), json={
        "signed_transaction": rig.txn(rig.token("u1")), "plan": "pro", "videos": 9999, "expires_at": 4_000_000_000, "price": "0.00"})
    assert r.status_code == 200 and r.json()["entitlement"]["plan"] == "plus" and r.json()["entitlement"]["videos"] is None


def test_other_accounts_purchase_and_foreign_binding(rig):
    t1 = rig.token("u1")
    rig.token("u2")
    signed = rig.txn(t1)
    assert post_txn(rig, "u1", signed).status_code == 200
    r = post_txn(rig, "u2", signed)                       # u2 replays u1's receipt
    assert r.status_code == 403 and r.json()["error"] == "app_account_token_mismatch"
    assert rig.ledger.get_entitlement("story-u2") is None or rig.ledger.get_entitlement("story-u2").plan != "plus"


def test_orphan_subscription_is_moved_to_the_signed_in_account(rig):
    # A deleted account's (or another environment's) subscription on this Apple ID: nobody here owns it.
    rig.token("u1")
    r = post_txn(rig, "u1", rig.txn("6f1c2b3a-0000-4000-8000-00000000dead"))
    assert r.status_code == 200 and r.json()["entitlement"]["plan"] == "plus"


def test_missing_app_account_token_is_rejected(rig):
    rig.token("u1")
    r = post_txn(rig, "u1", rig.txn(None))
    assert r.status_code == 422 and r.json()["error"] == "missing_app_account_token"


def test_wrong_product_and_wrong_environment_are_rejected(rig):
    tok = rig.token("u1")
    assert post_txn(rig, "u1", rig.txn(tok, product="com.lingzhang.story.pro.monthly")).json()["error"] == "product_not_allowed"
    assert post_txn(rig, "u1", rig.txn(tok, env="Production")).json()["error"] == "wrong_environment"


# ---- notifications ----------------------------------------------------------------------------------------------
def note(rig, ntype, tok, *, uuid="11111111-1111-4111-8111-111111111111", subtype=None, signed_s=T0 + 40, txn_kw=None):
    txn = fx.txn_payload(token=tok, purchase_ms=T0 * MS, expires_ms=(T0 + 30 * 86400) * MS, signed_ms=signed_s * MS,
                         **(txn_kw or {}))
    p = fx.notification_payload(rig.chain, ntype=ntype, subtype=subtype, uuid=uuid, txn=txn, signed_ms=signed_s * MS)
    return fx.sign(rig.chain, p)


def test_notification_endpoint_is_reachable_without_a_bearer_token(rig):
    tok = rig.token("u1")
    rig.ledger.index_apple_token("story-u1", tok)
    r = rig.c.post("/v1/billing/apple-notifications", json={"signedPayload": note(rig, "SUBSCRIBED", tok, subtype="INITIAL_BUY")})
    assert r.status_code == 200 and r.json()["outcome"] == "applied_active"
    assert rig.ledger.get_entitlement("story-u1").plan == "plus"


def test_notification_forgery_is_rejected_and_changes_nothing(rig):
    tok = rig.token("u1")
    rig.ledger.index_apple_token("story-u1", tok)
    attacker = fx.make_chain()
    forged = fx.sign(attacker, fx.notification_payload(attacker, ntype="SUBSCRIBED", txn=fx.txn_payload(token=tok)))
    for body in ({"signedPayload": forged}, {"signedPayload": "garbage"}, {"signedPayload": 7}, {}):
        r = rig.c.post("/v1/billing/apple-notifications", json=body)
        assert r.status_code in (422,), (body, r.status_code)
    assert rig.ledger.get_entitlement("story-u1") is None or rig.ledger.get_entitlement("story-u1").plan != "plus"


def test_duplicate_notification_delivery_is_idempotent(rig):
    tok = rig.token("u1")
    rig.ledger.index_apple_token("story-u1", tok)
    n = note(rig, "SUBSCRIBED", tok)
    assert rig.c.post("/v1/billing/apple-notifications", json={"signedPayload": n}).json()["outcome"] == "applied_active"
    assert rig.c.post("/v1/billing/apple-notifications", json={"signedPayload": n}).json()["outcome"] == "duplicate"


def test_unprovisioned_environment_returns_503_not_a_grant(monkeypatch):
    monkeypatch.delenv("STORY_USER_USAGE_TABLE", raising=False)
    app = create_app()
    app.state._jwt_verifier_override = FakeVerifier()
    app.state._identity_store_override = FakeIdentity()
    c = TestClient(app)
    assert c.post("/v1/billing/transactions", headers=_auth("u1"), json={"signed_transaction": "x"}).status_code == 503
    assert c.post("/v1/billing/apple-notifications", json={"signedPayload": "x"}).status_code == 503


def test_entitlement_exposes_the_plus_offer_in_every_mode(rig, monkeypatch):
    for mode in (None, "off", "observe", "enforce"):
        if mode is None:
            monkeypatch.delenv("STORY_BILLING_MODE", raising=False)
        else:
            monkeypatch.setenv("STORY_BILLING_MODE", mode)
        r = rig.c.get("/v1/billing/entitlement", headers=_auth("u1"))
        assert r.status_code == 200
        # `unlimited` is the V2 field; videos/moments stay ONLY so contract-1 builds still decode (B5), they are not a limit
        assert r.json()["offer"]["plus"] == {"product_id": "com.lingzhang.story.plus.monthly", "unlimited": True,
                                             "videos": 12, "moments": 100}


def test_off_mode_entitlement_gives_the_purchase_token_and_shows_plus_after_buying(rig):
    # billing OFF (mode unset): the app can still obtain its appAccountToken, buy, and see Plus; limits are not enforced
    first = rig.c.get("/v1/billing/entitlement", headers=_auth("u1")).json()
    assert first["billing_mode"] == "off" and first["enforced"] is False and "plan" not in first
    token = first["apple_app_account_token"]
    assert token == rig.token("u1")
    assert post_txn(rig, "u1", rig.txn(token)).status_code == 200
    after = rig.c.get("/v1/billing/entitlement", headers=_auth("u1")).json()
    assert after["plan"] == "plus" and after["status"] == "plus_active" and after["enforced"] is False
    assert after["billing_mode"] == "off"


# ---- production accepts App Review / TestFlight Sandbox purchases (owner 2026-11-28) -----------------------------
@pytest.fixture()
def prod_rig(tmp_path, monkeypatch):
    from billing.apple import PRODUCTION, allowed_environments
    monkeypatch.setenv("STORY_ENVIRONMENT", "production")
    monkeypatch.delenv("STORY_BILLING_MODE", raising=False)
    envs = allowed_environments("production")
    assert envs == (PRODUCTION, SANDBOX)
    chain = fx.make_chain()
    ledger = BillingLedger(ddb=FakeDDB(), table="t", clock=lambda: T0)
    verifier = AppStoreVerifier(envs, roots_dir=fx.write_root(chain, tmp_path / "roots"), online_checks=False)
    app = create_app()
    app.state._jwt_verifier_override = FakeVerifier()
    app.state._identity_store_override = FakeIdentity()
    app.state._apple_billing_override = AppleBilling(ledger, verifier, environments=envs, clock=lambda: T0)

    class R:
        pass
    r = R()
    r.c, r.ledger = TestClient(app), ledger
    r.token = lambda sub: ledger.get_or_create_apple_account_token(f"story-{sub}")
    r.txn = lambda tok, **kw: fx.sign(chain, fx.txn_payload(token=tok, purchase_ms=T0 * MS, expires_ms=(T0 + 30 * 86400) * MS,
                                                            signed_ms=T0 * MS, **kw))
    return r


def _store_env(ledger, uid):
    item = ledger._ddb.items.get(("story-" + uid, f"{ledger.ns}entitlement")) or {}
    return item.get("b_store_env", {}).get("S")


@pytest.mark.parametrize("env", ["Sandbox", "Production"])
def test_production_accepts_sandbox_and_production_purchases_and_records_the_store_env(prod_rig, env):
    r = post_txn(prod_rig, "u1", prod_rig.txn(prod_rig.token("u1"), env=env))
    assert r.status_code == 200, r.text
    assert r.json()["entitlement"]["plan"] == "plus"
    assert _store_env(prod_rig.ledger, "u1") == env
