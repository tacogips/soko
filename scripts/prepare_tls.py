"""Prepare the pinned Odin core TLS package with checked zero-progress I/O.

Run from any directory. Leave the shared toolchain untouched. Fail closed
on changes to either loop so the patch is reviewed on a toolchain upgrade.
"""
from pathlib import Path
from subprocess import check_output
from tempfile import TemporaryDirectory

source = Path(check_output(["odin", "root"], text=True).strip()) / "core/crypto/tls"
target = Path(__file__).resolve().parents[1] / ".raven/tls"
files = {p.name: p.read_bytes() for p in source.glob("*.odin")}
buffer = files["tls_buffer.odin"].decode()
for op, args, err in [
    ("recv", "buf.b[buf.off+i:buf.off+n]", "Unexpected_EOF"),
    ("send", "b[i:]", "Short_Write"),
]:
    call = f"net.{op}_tcp(sock, {args}) or_return"
    line = f"\t\ti += {call}\n"
    if buffer.count(line) != 1:
        raise SystemExit(f"Review the Odin core TLS {op} loop before building")
    buffer = buffer.replace(line, f"""\t\tcount := {call}
\t\tif count == 0 {{return io.Error.{err}}}
\t\ti += count
""")
files["tls_buffer.odin"] = buffer.encode()
target.mkdir(parents=True, exist_ok=True)
with TemporaryDirectory(dir=target.parent) as tmp:
    for name, data in files.items():
        dest = target / name
        if dest.exists() and dest.read_bytes() == data:
            continue
        staged = Path(tmp) / name
        staged.write_bytes(data)
        staged.replace(dest)
