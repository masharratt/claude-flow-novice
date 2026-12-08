#!/usr/bin/env python3
"""Build the multipart body for a Jev systemone image request.

Used by .claude/cfn-scripts/jev-systemone.sh when stdin carries an "assets"
map. Reads that stdin JSON, writes the multipart body to argv[2] and prints
the content type on stdout. argv[1] is the resolved model.

Stdin assets: {ref: {"type": "image", "file": "/abs/path.jpg"}}. Each ref must
appear as a string value in state or questions. Files must be baseline JPEGs
of 280..1568 px per side (the Jev images contract) and at most 16 MiB each,
32 MiB total. The local path is never sent: the request part names the image
part by its ref. Any problem prints one line to stderr and exits 1, before
anything is sent.
"""
import json
import re
import sys
import uuid
from pathlib import Path

MAX_IMAGE = 16 * 1024 * 1024
MAX_BODY = 32 * 1024 * 1024
MIN_SIDE, MAX_SIDE = 280, 1568
SOF_BASELINE = 0xC0
# Other start-of-frame markers (progressive, lossless, arithmetic) and start of
# scan: reaching one of these first means the image is not a baseline JPEG.
SOF_OTHER = {0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF, 0xDA}
REF_RE = re.compile(r"[A-Za-z0-9_-]{1,128}")


def baseline_jpeg(path):
    p = Path(path)
    if not p.is_absolute() or not p.is_file():
        raise ValueError("image file must be an existing absolute path")
    with p.open("rb") as f:
        data = f.read(MAX_IMAGE + 1)
    if len(data) > MAX_IMAGE or data[:2] != b"\xff\xd8":
        raise ValueError("image is not a JPEG of at most 16 MiB")
    i = 2
    while i + 4 <= len(data) and data[i] == 0xFF:
        while i < len(data) and data[i] == 0xFF:
            i += 1
        if i + 3 > len(data):
            break
        marker = data[i]
        i += 1
        seg = int.from_bytes(data[i:i + 2], "big")
        if seg < 2 or i + seg > len(data):
            break
        if marker == SOF_BASELINE and seg >= 8:
            h = int.from_bytes(data[i + 3:i + 5], "big")
            w = int.from_bytes(data[i + 5:i + 7], "big")
            if data[i + 2] == 8 and MIN_SIDE <= w <= MAX_SIDE and MIN_SIDE <= h <= MAX_SIDE:
                return data
            break
        if marker in SOF_OTHER:
            break
        i += seg
    raise ValueError("image must be a baseline JPEG, 280..1568 px per side")


def string_values(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for v in node.values():
            yield from string_values(v)
    elif isinstance(node, list):
        for v in node:
            yield from string_values(v)


def build(obj, model):
    assets = obj.get("assets")
    if not isinstance(assets, dict) or not assets:
        raise ValueError("assets must be a non-empty object")
    req = {"model": model, "state": obj["state"], "questions": obj["questions"], "assets": {}}
    used = set(string_values([req["state"], req["questions"]]))
    boundary = uuid.uuid4().hex
    parts, total = [], 0
    for ref, asset in assets.items():
        if not REF_RE.fullmatch(ref) or ref == "request":
            raise ValueError("invalid asset ref")
        if not isinstance(asset, dict) or set(asset) != {"type", "file"} or asset["type"] != "image":
            raise ValueError("asset %s must be {type: image, file}" % ref)
        if ref not in used:
            raise ValueError("asset %s is not referenced in state or questions" % ref)
        data = baseline_jpeg(asset["file"])
        total += len(data)
        if total > MAX_BODY:
            raise ValueError("images exceed 32 MiB")
        req["assets"][ref] = {"type": "image", "part": ref}
        parts.append((ref, data))
    body = ('--%s\r\nContent-Disposition: form-data; name="request"\r\n'
            'Content-Type: application/json\r\n\r\n' % boundary).encode() + json.dumps(req).encode()
    for ref, data in parts:
        body += ('\r\n--%s\r\nContent-Disposition: form-data; name="%s"; filename="%s.jpg"\r\n'
                 'Content-Type: image/jpeg\r\n\r\n' % (boundary, ref, ref)).encode() + data
    body += ("\r\n--%s--\r\n" % boundary).encode()
    if len(body) > MAX_BODY:
        raise ValueError("request exceeds 32 MiB")
    return body, "multipart/form-data; boundary=" + boundary


def main():
    try:
        body, ctype = build(json.load(sys.stdin), sys.argv[1])
        Path(sys.argv[2]).write_bytes(body)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        print(str(e) or type(e).__name__, file=sys.stderr)
        return 1
    print(ctype)
    return 0


if __name__ == "__main__":
    sys.exit(main())
