"""Production request policy against disposable local state and offline transports."""

import os
from pathlib import Path

from website.settings.production import *

ROOT = Path(os.environ["REHEARSAL_ROOT"])
EMAIL_BACKEND = "django.core.mail.backends.dummy.EmailBackend"
OBSERVABILITY_EVENT_BACKENDS = ["noop"]
PUBLIC_MEDIA_STORE_BACKEND = "local"
PUBLIC_MEDIA_LOCAL_ROOT = ROOT / "public"
MEDIA_ROOT = ROOT / "media"
STATIC_ROOT = ROOT / "static"
CATALOGUE_MEDIA_INDEX_BACKGROUND_REFRESH = False
COMMUNITY_BASE = {
    **COMMUNITY_BASE,
    "MAIL_BACKEND": "memory",
    "RELAY_BASE_URL": "",
    "RELAY_API_KEY": "",
}

# Keep real durable intent creation and postpone every configured handler that
# could be reached by this suite. The rehearsal starts no job worker.
COMMUNITY_BASE["JOBS_DEFERRED_HANDLERS"] = [
    *COMMUNITY_BASE.get("JOBS_DEFERRED_HANDLERS", ()),
    "content_sync.course_repository_sync.import_commit",
]
