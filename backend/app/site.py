"""Serves the whole product from one address: the API under /api (as the dev server's
proxy does) and the built web app for everything else. Used when hosted (see Dockerfile):
uvicorn app.site:site. Local development keeps running app.main:app on its own."""
import mimetypes
import os
from pathlib import Path

from fastapi import FastAPI
from starlette.exceptions import HTTPException
from starlette.staticfiles import StaticFiles

from .main import app as api
from .main import lifespan

# Windows can have these wrong in its registry, and browsers refuse scripts with the wrong type.
mimetypes.add_type("text/javascript", ".js")
mimetypes.add_type("text/css", ".css")

WEB_DIR = Path(os.environ.get("WEB_DIR", str(Path(__file__).resolve().parents[2] / "frontend" / "dist")))
HEADERS = {
    "X-Robots-Tag": "noindex",
    "X-Frame-Options": "DENY",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",  # invitation links carry their token in the address
}


class WebApp(StaticFiles):
    """The app's own pages (/projects/...) are not files, so they all load index.html."""

    async def get_response(self, path, scope):
        try:
            response = await super().get_response(path, scope)
        except HTTPException as exc:
            if exc.status_code != 404 or path.replace("\\", "/").startswith("assets/"):
                raise
            response = await super().get_response("index.html", scope)
        if response.headers.get("content-type", "").startswith("text/html"):
            response.headers["Cache-Control"] = "no-cache"  # so a new release shows at once
        return response


site = FastAPI(lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)


@site.middleware("http")
async def security_headers(request, call_next):
    response = await call_next(request)
    for name, value in HEADERS.items():
        response.headers.setdefault(name, value)
    return response


site.mount("/api", api)
site.mount("/", WebApp(directory=WEB_DIR, html=True))
