from functools import lru_cache

from supabase import Client, create_client

from .config import get_settings


@lru_cache
def get_service_client() -> Client:
    """The single write path. Uses service_role, which bypasses RLS: every function
    that uses this MUST scope by organization_id taken from the verified context."""
    s = get_settings()
    return create_client(s.supabase_url, s.supabase_service_role_key)
