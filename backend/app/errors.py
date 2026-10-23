from fastapi import HTTPException
from postgrest.exceptions import APIError

# Database functions raise SQLSTATE PT403 / PT404 / PT409 / PT422 with a message
# written for people; PostgREST passes both through.
_STANDARD = {
    "23505": (409, "That already exists."),
    "23503": (409, "That is still referenced by other records."),
    "22P02": (422, "Invalid identifier."),
}


def db_error(exc: APIError) -> HTTPException:
    """Turn a database error into an HTTP error by its code, not its message text."""
    code = exc.code or ""
    if code.startswith("PT") and code[2:].isdigit():
        return HTTPException(int(code[2:]), exc.message or "Request failed")
    if code in _STANDARD:
        status, message = _STANDARD[code]
        return HTTPException(status, message)
    return HTTPException(422, "The request could not be completed")
