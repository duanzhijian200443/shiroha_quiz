"""Build a local .shiroha-content snapshot from its final questions.json bytes."""

import argparse
import hashlib
import io
import json
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4
from zipfile import ZIP_DEFLATED, ZipFile

MAX_PAYLOAD = 1024 * 1024


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate JSON key")
        result[key] = value
    return result


def reject_constant(_):
    raise ValueError("Invalid JSON number")


def pack(source: Path, destination: Path) -> None:
    if destination.suffix != ".shiroha-content":
        raise ValueError("Use the .shiroha-content extension")
    with source.open("rb") as stream:
        payload = stream.read(MAX_PAYLOAD + 1)
    if len(payload) > MAX_PAYLOAD:
        raise ValueError("Payload exceeds 1 MiB")
    doc = json.loads(payload.decode("utf-8"), object_pairs_hook=unique_object,
                     parse_constant=reject_constant)
    if (not isinstance(doc, dict) or set(doc) != {"schemaVersion", "items"}
            or type(doc["schemaVersion"]) is not int or doc["schemaVersion"] != 1
            or not isinstance(doc["items"], list) or not 1 <= len(doc["items"]) <= 50):
        raise ValueError("Expected a v1 questions.json containing 1 to 50 items")

    manifest = {
        "format": "shiroha.question-snapshot",
        "formatVersion": 1,
        "packageId": str(uuid4()),
        "createdAt": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
        "producerVersion": "offline-1",
        "itemCount": len(doc["items"]),
        "payload": {"path": "questions.json", "bytes": len(payload),
                    "sha256": hashlib.sha256(payload).hexdigest()},
        "includesLearningHistory": False,
        "includesCredentials": False,
    }
    output = io.BytesIO()
    with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
        archive.writestr("manifest.json", json.dumps(manifest).encode("utf-8"))
        archive.writestr("questions.json", payload)
    with destination.open("xb") as stream:
        stream.write(output.getbuffer())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("questions", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pack(args.questions, args.output)
