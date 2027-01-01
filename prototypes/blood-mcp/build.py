"""Build the versioned Blood server and verify the actual stdio catalog before install."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


def build(compiler, output, version):
    if not re.fullmatch(r"[a-zA-Z0-9.+_-]+", version):
        raise ValueError("Invalid mac-use version")
    source = Path(__file__).resolve().parent
    output = Path(output).resolve()
    compiler = Path(compiler).resolve()
    # Use a stable workspace for Blood's incremental compiler cache. Generate
    # VERSION from the same input as the native tools, never in the checkout.
    package = output / "blood-src"
    package.mkdir(exist_ok=True)
    names = {p.name for p in source.glob("*.blood") if p.name != "version.blood"} | {"package.lock"}
    for old in package.glob("*.blood"):
        if old.name not in names and old.name != "version.blood":
            old.unlink()
    for name in names:
        shutil.copyfile(source / name, package / name)
    (package / "version.blood").write_text(
        'namespace bridge\n\npriv const VERSION: str = "' + version + '"\n')
    # Blood's --frozen requires cached packages even for the fetch command.
    subprocess.run([compiler, "pkg", "fetch"], check=True, cwd=package)
    if (package / "package.lock").read_bytes() != (source / "package.lock").read_bytes():
        raise RuntimeError("Blood fetch changed the staged package.lock. Check the pinned dependencies.")
    subprocess.run([compiler, "lint", "--frozen"], check=True, cwd=package)
    with tempfile.TemporaryDirectory(dir=output, prefix=".blood-") as stage:
        binary = Path(stage) / "mac-use-mcp-blood"
        subprocess.run([compiler, "build", "bridge.main", "--release", "--frozen", "-o", binary],
                       check=True, cwd=package)
        for exe in (binary, output / "mac-use-mcp"):
            info = json.loads(subprocess.check_output([exe, "--version"], timeout=10))
            if not info.get("ok") or info.get("version") != version:
                raise RuntimeError(f"{exe.name} version does not match {version}")
        request = {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}
        raw = subprocess.check_output([binary, "--jobs", "auto"], input=json.dumps(request).encode() + b"\n",
                                      timeout=10)
        catalog = {t["name"] for t in json.loads(raw)["result"]["tools"]}
        if catalog != {"browser", "desktop", "apps", "clipboard", "files", "notify", "parallel", "workflow"}:
            raise RuntimeError("Unexpected Blood MCP catalog")
        binary.replace(output / binary.name)
    print(f"Verified mac-use-mcp-blood {version} and eight MCP tools")


if __name__ == "__main__":
    build(*sys.argv[1:])
