"""Test server for StreamDownload: range requests by Starlette's FileResponse, plus failures."""
import hashlib
import os
import sys
import tempfile
from collections import Counter

import uvicorn
from starlette.applications import Starlette
from starlette.responses import FileResponse, PlainTextResponse, Response, StreamingResponse
from starlette.routing import Route

DATA = os.urandom(20 * 2**20 + 12345)
PATH = os.path.join(tempfile.mkdtemp(), "a.ipa")
open(PATH, "wb").write(DATA)
seen = Counter()


def start(request):
    return int(request.headers.get("range", "bytes=0-").split("=")[1].split("-")[0])


async def flaky(request):
    seen[start(request)] += 1
    if start(request) % (3 * 2**20) == 2**20 and seen[start(request)] == 1:
        return Response(status_code=502)
    return FileResponse(PATH)


async def broken(request):
    return Response(status_code=502) if start(request) >= 5 * 2**20 else FileResponse(PATH)


async def changed(request):
    r = FileResponse(PATH)
    if start(request) >= 5 * 2**20:
        r.headers["etag"] = '"other"'
    return r


async def plain(request):
    return StreamingResponse(iter([DATA]))


uvicorn.run(Starlette(routes=[
    Route("/sha", lambda r: PlainTextResponse(hashlib.sha256(DATA).hexdigest())),
    Route("/file", lambda r: FileResponse(PATH)), Route("/flaky", flaky), Route("/broken", broken),
    Route("/changed", changed), Route("/plain", plain)]), port=int(sys.argv[1]), log_level="warning")
