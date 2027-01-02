"""Requests to Home Assistant, the Supervisor and the cloud."""

from __future__ import annotations

import json
from typing import Any

import aiohttp

from .core import App


class RequestError(Exception):
    """A request failed; the text is for the log. status is the HTTP status, or 0 without an answer."""

    def __init__(self, text: str, status: int = 0) -> None:
        super().__init__(text)
        self.status = status


async def request(method: str, url: str, *, body: Any = None, token: str = "", timeout: float = 20) -> Any:
    """Send and read JSON. Templates of Home Assistant answer with plain text, which is returned as it is."""
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    try:
        async with (
            aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=timeout)) as session,
            session.request(method, url, json=body, headers=headers) as answer,
        ):
            text = await answer.text()
            if answer.status >= 400:
                raise RequestError(f"HTTP {answer.status} ({answer.reason})", answer.status)
    except TimeoutError as error:
        raise RequestError("no answer in time") from error
    except aiohttp.ClientError as error:
        raise RequestError(str(error) or type(error).__name__) from error
    try:
        return json.loads(text)
    except ValueError:
        return text


async def home_assistant(app: App, path: str, body: Any = None, timeout: float = 20) -> Any:
    """API of Home Assistant. With a body it is a POST request."""
    if not app.config["supervisor_token"]:
        raise RequestError("Home Assistant is not available")
    url = f"{app.config['supervisor_url']}/core/api/{path}"
    return await request("GET" if body is None else "POST", url, body=body, token=app.config["supervisor_token"], timeout=timeout)


async def template(app: App, text: str, timeout: float = 15) -> Any:
    return await home_assistant(app, "template", {"template": text}, timeout)
