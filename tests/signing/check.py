"""Create the comparison corpus and hold it against the recorded answers of the former Rust client."""
from datetime import datetime, timezone
from hashlib import sha256
import hmac
from itertools import product
from pathlib import Path
import runpy
import urllib.parse as url

# SHA-256 of the 768 cases with the answers of the former Rust client (soko-s3-core at
# b3bc31fd, Rust 1.100.1), run for the last time on 2026-12-30. Equal bytes mean equal answers.
ANSWERS = "080dd0f217428594d88cf69fc39ee567c24096ab178e7c7ce688f3069319fdd7"
HOST = "objects.example.test:9443"


def output() -> Path:
    helper = Path(__file__).resolve().parents[2] / "scripts/raven_output.py"
    return runpy.run_path(str(helper))["output"]()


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


def corpus():
    """The bytes of the corpus: every case with the answer of the Python calculation."""
    return "".join("\t".join((*row, expected(row))) + "\n" for row in cases()).encode()


def main():
    data = corpus()
    if sha256(data).hexdigest() != ANSWERS:
        raise SystemExit("signing corpus: the answers differ from the recorded ones of the Rust client")
    out = output() / "signing-oracle"
    out.mkdir(parents=True, exist_ok=True)
    (out / "vectors.tsv").write_bytes(data)
    print(f"{len(data.splitlines())} authorization headers match the recorded answers of the Rust client")


if __name__ == "__main__":
    main()
