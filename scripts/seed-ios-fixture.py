#!/usr/bin/env python3
"""Seed a completed note in a disposable simulator for UI persistence tests."""
import datetime
import json
from pathlib import Path
import sys

container = Path(sys.argv[1])
if sys.argv[2:] not in ([], ["--long-list"], ["--paged-history"]):
    raise SystemExit("Expected a simulator app data directory and optional --long-list or --paged-history")
if not container.is_absolute() or not container.is_dir() or "CoreSimulator" not in container.parts:
    raise SystemExit("Expected an existing simulator app data directory")
fixture = Path(__file__).resolve().parents[1] / "iOS/UITests/Fixtures/tone.m4a"
playback_fixture = fixture.with_name("tone-10s.m4a")
for required in (fixture, playback_fixture):
    if not required.is_file():
        raise SystemExit(f"Required audio fixture is missing: {required}")
library = container / "Documents/Recordings"
library.mkdir(parents=True, exist_ok=True)
for path in library.glob("*-ios-paging-fixture.json"):
    path.unlink()
if sys.argv[2:] == ["--paged-history"]:
    # Timestamped filenames exercise the same newest-first page boundaries as recordings.
    for index in range(125):
        started = datetime.datetime(2020, 1, 1, tzinfo=datetime.timezone.utc) + datetime.timedelta(seconds=index)
        identifier = f"{started.strftime('%Y-%m-%dT%H-%M-%SZ')}-ios-paging-fixture"
        metadata = library / f"{identifier}.json"
        if index == 0:
            metadata.write_text("{")
        else:
            metadata.write_text(json.dumps({
                "id": identifier, "title": f"History fixture {index}",
                "startedAt": started.isoformat(timespec="seconds").replace("+00:00", "Z"),
                "status": "complete", "model": "whisper-large-v3-turbo", "language": "en",
                "prompt": "", "contextTerms": [], "audioFile": f"{identifier}.m4a",
            }))
    print(f"Seeded 125 history metadata files in {library}; the oldest is unreadable")
    raise SystemExit(0)

base = {
    "startedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
    "status": "complete", "model": "whisper-large-v3-turbo", "language": "en",
    "prompt": "", "contextTerms": [], "durationSeconds": 1, "requestMilliseconds": 1, "requestID": "fixture",
}


def seed(identifier, title, audio, **fields):
    path = library / f"{identifier}.m4a"
    path.write_bytes(audio)
    record = dict(base, id=identifier, title=title, audioFile=path.name, audioBytes=path.stat().st_size, **fields)
    (library / f"{identifier}.json").write_text(json.dumps(record))


def transcript(identifier):
    text = "Original fixture transcript."
    (library / f"{identifier}.txt").write_text(text)
    (library / f"{identifier}.response.json").write_text(json.dumps({"text": text}))


tone = fixture.read_bytes()
(library / "ios-ui-fixture.md").unlink(missing_ok=True)
seed("ios-ui-fixture", "UI test fixture", tone)
transcript("ios-ui-fixture")

# Dedicated rows for destructive UI checks; never reuse the editor fixture.
for suffix in ("a", "b"):
    identifier = f"ios-delete-fixture-{suffix}"
    seed(identifier, f"Delete fixture {suffix.upper()}", tone)
    transcript(identifier)

seed("ios-recovery-fixture", "Unfinished fixture", tone, status="recording")
(library / "ios-recovery-fixture.md").write_text("Retained recovery text.")

seed("ios-unreadable-text-fixture", "Unreadable edited note", tone)
(library / "ios-unreadable-text-fixture.md").write_bytes(bytes([0xff]))
(library / "ios-unreadable-text-fixture.txt").write_text("Recoverable machine transcript.")

# Keep the permission-denial fixture separate from the normal persistence checks.
for pattern in ("ios-feedback-fixture-*", "ios-corrupt-audio-fixture.*", "ios-playback-fixture.*"):
    for path in library.glob(pattern):
        path.unlink()
if sys.argv[2:]:
    for index in range(20):
        seed(f"ios-feedback-fixture-{index:02}", f"Earlier note {index + 1}", tone,
             startedAt="2020-01-01T00:00:00Z")
else:
    # Playback recovery uses real corrupt and playable files, without app test modes.
    seed("ios-corrupt-audio-fixture", "Corrupt audio fixture", b"This is not an audio file.")
    transcript("ios-corrupt-audio-fixture")
    seed("ios-playback-fixture", "Playback fixture", playback_fixture.read_bytes(), durationSeconds=10)
    transcript("ios-playback-fixture")
print(f"Seeded UI test fixtures in {library}")
