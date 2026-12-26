from __future__ import annotations

import base64
import hashlib
import hmac
import json
import time
from collections import defaultdict
from typing import Optional

from fastapi import Depends, HTTPException, Query, Request, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

from .config import AppConfig

_bearer = HTTPBearer(auto_error=False)


class AuthManager:
    MAX_FAILURES = 8
    WINDOW_SECONDS = 300
    LOCKOUT_SECONDS = 300

    def __init__(self, config: AppConfig) -> None:
        self.config = config
        self._failures: dict[str, list[float]] = defaultdict(list)
        self._lockouts: dict[str, float] = {}

    def _client_ip(self, request: Request) -> str:
        xff = request.headers.get("x-forwarded-for")
        if xff:
            return xff.split(",")[0].strip()
        return request.client.host if request.client else "unknown"

    def check_rate_limit(self, ip: str) -> None:
        now = time.time()
        until = self._lockouts.get(ip, 0.0)
        if now < until:
            remaining = int(until - now) + 1
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail=f"尝试次数过多，请 {remaining} 秒后再试",
            )

    def verify_pin(self, pin: str, request: Request) -> str:
        ip = self._client_ip(request)
        self.check_rate_limit(ip)

        expected = str(self.config.pin).strip()
        provided = str(pin).strip()
        if not expected or not hmac.compare_digest(expected, provided):
            now = time.time()
            recent = [t for t in self._failures[ip] if now - t < self.WINDOW_SECONDS]
            recent.append(now)
            self._failures[ip] = recent
            if len(recent) >= self.MAX_FAILURES:
                self._lockouts[ip] = now + self.LOCKOUT_SECONDS
                self._failures[ip] = []
                raise HTTPException(
                    status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                    detail=f"密码错误次数过多，已锁定 {self.LOCKOUT_SECONDS // 60} 分钟",
                )
            left = self.MAX_FAILURES - len(recent)
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail=f"访问密码/PIN 不正确（剩余 {left} 次机会）",
            )

        self._failures.pop(ip, None)
        self._lockouts.pop(ip, None)
        return self.issue_token()

    def issue_token(self) -> str:
        now = int(time.time())
        payload = {
            "iat": now,
            "exp": now + int(self.config.token_ttl_hours) * 3600,
            "v": 1,
        }
        raw = base64.urlsafe_b64encode(
            json.dumps(payload, separators=(",", ":")).encode("utf-8")
        ).decode("ascii")
        sig = hmac.new(
            self.config.secret_key.encode("utf-8"),
            raw.encode("ascii"),
            hashlib.sha256,
        ).hexdigest()
        return f"{raw}.{sig}"

    def verify_token(self, token: Optional[str]) -> bool:
        if not token or "." not in token:
            return False
        raw, sig = token.rsplit(".", 1)
        expected_sig = hmac.new(
            self.config.secret_key.encode("utf-8"),
            raw.encode("ascii"),
            hashlib.sha256,
        ).hexdigest()
        if not hmac.compare_digest(sig, expected_sig):
            return False
        try:
            payload = json.loads(base64.urlsafe_b64decode(raw.encode("ascii")).decode("utf-8"))
            if int(payload.get("exp", 0)) < int(time.time()):
                return False
            return True
        except Exception:
            return False

    def dependency(self):
        async def _verify(
            creds: Optional[HTTPAuthorizationCredentials] = Depends(_bearer),
            token: Optional[str] = Query(default=None),
        ) -> str:
            tok = creds.credentials if creds else token
            if not self.verify_token(tok):
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="未授权或登录已过期，请重新输入访问密码",
                )
            return tok or ""

        return _verify
