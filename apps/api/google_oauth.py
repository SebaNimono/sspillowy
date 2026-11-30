import os
from urllib.parse import urlencode

import httpx
from fastapi import APIRouter
from fastapi.responses import RedirectResponse

from oauth_common import (
    consume_state,
    frontend_redirect,
    issue_state,
    map_google_token_error,
    redirect_oauth_error,
    save_session,
    state_mobile,
    state_remember,
)

GOOGLE_CLIENT_ID = os.getenv("GOOGLE_CLIENT_ID", "").strip()
GOOGLE_CLIENT_SECRET = os.getenv("GOOGLE_CLIENT_SECRET", "").strip()
GOOGLE_REDIRECT_URI = os.getenv(
    "GOOGLE_REDIRECT_URI",
    "http://localhost:8000/api/v1/auth/google/callback",
).strip()

router = APIRouter(prefix="/api/v1/auth", tags=["Auth"])


@router.get("/google")
async def google_login(remember: bool = False, login_hint: str | None = None, mobile: bool = False):
    if not (GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET):
        return redirect_oauth_error("google_not_configured", mobile=mobile)

    query = {
        "client_id": GOOGLE_CLIENT_ID,
        "redirect_uri": GOOGLE_REDIRECT_URI,
        "response_type": "code",
        "scope": "openid email profile",
        "state": issue_state(remember, mobile=mobile),
        "access_type": "online",
    }
    hint = (login_hint or "").strip()
    if hint:
        query["login_hint"] = hint
    else:
        query["prompt"] = "select_account"
    params = urlencode(query)
    return RedirectResponse(f"https://accounts.google.com/o/oauth2/v2/auth?{params}", status_code=302)


@router.get("/google/callback")
async def google_callback(code: str | None = None, state: str | None = None, error: str | None = None):
    state_data = consume_state(state)
    is_mobile = state_mobile(state_data)

    if error:
        return redirect_oauth_error(error, mobile=is_mobile)
    if not code or not state_data:
        return redirect_oauth_error("invalid_state", mobile=is_mobile)

    try:
        async with httpx.AsyncClient(timeout=20.0) as client:
            token_res = await client.post(
                "https://oauth2.googleapis.com/token",
                data={
                    "client_id": GOOGLE_CLIENT_ID,
                    "client_secret": GOOGLE_CLIENT_SECRET,
                    "code": code,
                    "grant_type": "authorization_code",
                    "redirect_uri": GOOGLE_REDIRECT_URI,
                },
                headers={"Accept": "application/json"},
            )
            if token_res.is_error:
                code_key, detail = map_google_token_error(token_res)
                return redirect_oauth_error(code_key, detail, mobile=is_mobile)

            access_token = token_res.json().get("access_token")
            if not access_token:
                return redirect_oauth_error("no_access_token", mobile=is_mobile)

            user_res = await client.get(
                "https://www.googleapis.com/oauth2/v3/userinfo",
                headers={"Authorization": f"Bearer {access_token}"},
            )
            if user_res.is_error:
                return redirect_oauth_error("google_profile_http", user_res.text[:120], mobile=is_mobile)

            profile = user_res.json()
    except httpx.HTTPError as exc:
        return redirect_oauth_error("google_http", str(exc)[:120], mobile=is_mobile)

    email = profile.get("email")
    if not email:
        return redirect_oauth_error("google_no_email", mobile=is_mobile)

    session_id = save_session(
        remember=state_remember(state_data),
        email=email,
        name=profile.get("name") or email.split("@")[0],
        avatar_url=profile.get("picture"),
        provider="google",
        provider_subject=str(profile.get("sub") or ""),
    )
    return frontend_redirect(f"sspillowy_session={session_id}", mobile=is_mobile)