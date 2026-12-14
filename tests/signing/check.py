"""Create a deterministic comparison corpus without fetching crates or using cloud credentials."""
from datetime import datetime, timezone
from hashlib import sha256
import hmac
from itertools import product
from pathlib import Path
import shutil
import subprocess
import urllib.parse as url

BASE = "b3bc31fd55b53e565643ecd6ca0ede35b87aed96"
OUT = Path(".raven/signing-oracle")
HOST = "objects.example.test:9443"


def canonical(part):
    return url.quote_from_bytes(url.unquote_to_bytes(part), safe="")


def expected(case):
    method, target, region, seconds, token, payload = case
    date = datetime.fromtimestamp(int(seconds), timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    headers = {"host": HOST, "x-amz-content-sha256": payload,
               "x-amz-date": date, "x-amz-meta-label": "a b"}
    if token:
        headers["x-amz-security-token"] = token
    return authorization(method, target, region, headers, payload)


def authorization(method, target, region, headers, payload):
    date = headers["x-amz-date"]
    path, _, query = target.partition("?")
    path = "/".join(map(canonical, path.split("/")))
    pairs = []
    for item in filter(None, query.split("&")):
        key, _, value = item.partition("=")
        pairs.append((canonical(key), canonical(value)))
    query = "&".join(f"{k}={v}" for k, v in sorted(pairs))
    names = ";".join(sorted(headers))
    block = "".join(f"{k}:{headers[k]}\n" for k in sorted(headers))
    request = "\n".join([method, path, query, block, names, payload])
    chain = [date[:8], region, "s3", "aws4_request"]
    scope = "/".join(chain)
    key = b"AWS4fixture-only"
    for part in chain:
        key = hmac.digest(key, part.encode(), "sha256")
    digest = sha256(request.encode()).hexdigest()
    signed = f"AWS4-HMAC-SHA256\n{date}\n{scope}\n{digest}"
    sig = hmac.digest(key, signed.encode(), "sha256").hex()
    return f"AWS4-HMAC-SHA256 Credential=EXAMPLE/{scope}, SignedHeaders={names}, Signature={sig}"


def cases():
    for method, path, query, region, token, seconds in product(
        ["GET", "PUT", "HEAD", "DELETE"],
        ["/", "/bucket//a/./b/../", "/bucket/%e6%9d%b1%E4%BA%AC", "/bucket/a+b%20c%2Fd%25"],
        ["", "?acl", "?x=2&x=1&z=+&%61=%26", "?prefix=%E6%9D%B1&continuation-token=a%2Bb%3D&list-type=2"],
        ["us-east-1", "ap-northeast-1"], ["", "opaque/+=="], ["1445412480", "1709251199", "1709251200"]):
        payload = b"\0\xffabc" if method == "PUT" else b""
        yield method, path + query, region, seconds, token, sha256(payload).hexdigest()


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    base = OUT / BASE
    if not base.exists():
        archive = OUT / "source.tar"
        subprocess.run(["git", "archive", "-o", archive, BASE, "Cargo.toml", "Cargo.lock", "crates"], check=True)
        shutil.unpack_archive(archive, base, filter="data")
    dest = base / "crates/soko-s3-core/examples"
    dest.mkdir(exist_ok=True)
    shutil.copyfile(Path(__file__).with_name("oracle.rs"), dest / "oracle.rs")
    rows = list(cases())
    inputs = "".join("\t".join(row) + "\n" for row in rows)
    proc = subprocess.run(["mise", "x", "rust@1.100.1", "--", "cargo", "run", "--offline",
                           "--locked", "--quiet", "--manifest-path", base / "Cargo.toml",
                           "-p", "soko-s3-core", "--example", "oracle"],
                          input=inputs, stdout=subprocess.PIPE, text=True, check=True)
    answers = proc.stdout.splitlines()
    for i, (row, answer) in enumerate(zip(rows, answers, strict=True)):
        if expected(row) != answer:
            raise ValueError(f"Rust and reference mismatch at row {i} {row}")
    (OUT / "vectors.tsv").write_text("".join("\t".join((*r, a)) + "\n" for r, a in zip(rows, answers)))
    print(f"{len(rows)} Rust and Python authorization headers match")


if __name__ == "__main__":
    main()
