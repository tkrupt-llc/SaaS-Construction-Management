"""The API's routes as (method, path, route), for tests that check every route."""
from app.main import app

METHODS = {"GET", "POST", "PATCH", "PUT", "DELETE"}


def api_routes():
    # FastAPI 0.162+ keeps included routers as _IncludedRouter entries without a
    # path; their routes come from effective_route_contexts().
    for entry in app.routes:
        routes = entry.effective_route_contexts() if hasattr(entry, "effective_route_contexts") else [entry]
        for route in routes:
            for method in sorted(METHODS.intersection(getattr(route, "methods", None) or set())):
                yield method, route.path, route


def dependency_calls(route) -> list:
    # Plain Starlette routes (the docs pages) have no dependencies.
    dependant = getattr(route, "dependant", None)
    return [dep.call for dep in dependant.dependencies] if dependant else []


def required_permission(route) -> str | None:
    """The permission a route's require_permission dependency names, if any."""
    return next((call.required_permission for call in dependency_calls(route)
                 if getattr(call, "required_permission", None)), None)
