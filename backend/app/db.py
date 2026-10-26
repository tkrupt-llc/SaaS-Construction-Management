from functools import lru_cache

import httpx
from supabase import Client, ClientOptions, create_client

from .config import get_settings


@lru_cache
def get_service_client() -> Client:
    """The single write path. Uses service_role, which bypasses RLS: every function
    that uses this MUST scope by organization_id taken from the verified context."""
    s = get_settings()
    # One client is shared by every request thread. supabase-py defaults to HTTP/2,
    # whose single multiplexed connection is not safe across threads and fails under
    # concurrent requests (httpx.ReadError, WinError 10035 on Windows); HTTP/1.1
    # gives each thread its own pooled connection.
    http = httpx.Client(http2=False, timeout=30, follow_redirects=True)
    return create_client(s.supabase_url, s.supabase_service_role_key, ClientOptions(httpx_client=http))
