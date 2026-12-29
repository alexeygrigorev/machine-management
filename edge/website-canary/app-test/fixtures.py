"""Create and verify only synthetic rehearsal data."""

import hashlib
import os
import sys
from pathlib import Path

import django

MEMBER = "member@example.invalid"
OPERATOR = "operator@example.invalid"
WEBHOOK_HANDLER = "content_sync.course_repository_sync.import_commit"
EVENT_SLUG = "app-test-workshop"
SPEAKER = "fixture-speaker"


def seed():
    from allauth.account.models import EmailAddress
    from community_base.events.models import Host
    from content.models import ContentSource
    from django.contrib.auth import get_user_model
    from django.contrib.auth.models import Permission
    from django.contrib.sites.models import Site
    from test_support.reference_data import load_synced_site_pages

    Site.objects.filter(pk=1).update(domain="datatalks.club", name="DTC rehearsal")
    load_synced_site_pages()
    user_model = get_user_model()
    member = user_model.objects.create_user(
        username="fixture-member",
        email=MEMBER,
        password=os.environ["REHEARSAL_PASSWORD"],
        first_name="Rehearsal Member",
    )
    EmailAddress.objects.create(user=member, email=MEMBER, verified=True, primary=True)
    operator = user_model.objects.create_user(
        username="fixture-operator", email=OPERATOR, is_staff=True
    )
    operator.user_permissions.add(
        Permission.objects.get(
            content_type__app_label="event_registrants",
            codename="manage_events",
        )
    )
    Host.objects.create(
        slug=SPEAKER, name="Synthetic Speaker", kind="speaker", is_active=True
    )
    ContentSource.objects.create(
        stable_id="rehearsal-course",
        display_name="Synthetic Course",
        repository_owner="edge-fixtures",
        repository_name="rehearsal-course",
        branch="main",
        adapter_type="course_repository_v1",
        mount_path="/courses/rehearsal",
        enabled=True,
    )


def verify():
    from community_base.events.models import Event
    from community_base.jobs.models import JobIntent
    from core.models import IdempotencyRecord
    from django.conf import settings
    from django.contrib.auth import get_user_model

    assert (
        get_user_model().objects.get(email=MEMBER).preferred_timezone == "Europe/Berlin"
    )
    print("PASS database timezone persisted for synthetic member")
    jobs = JobIntent.objects.filter(handler=WEBHOOK_HANDLER)
    assert jobs.count() == 1
    assert (
        IdempotencyRecord.objects.filter(scope="github.course_repository").count() == 1
    )
    assert not jobs.get().external_id
    print("PASS one webhook receipt and one durable intent, no external dispatch")
    event = Event.objects.get(slug=EVENT_SLUG)
    from test_support.event_pictures import TEST_PICTURE_PNG

    expected = hashlib.sha256(TEST_PICTURE_PNG).hexdigest()
    files = list(Path(settings.PUBLIC_MEDIA_LOCAL_ROOT).rglob(f"{expected}.png"))
    assert len(files) == 1 and files[0].read_bytes() == TEST_PICTURE_PNG
    assert event.title == "Synthetic Edge Workshop"
    print("PASS one event persisted and uploaded PNG bytes match local media store")


if __name__ == "__main__":
    django.setup()
    {"seed": seed, "verify": verify}[sys.argv[1]]()
