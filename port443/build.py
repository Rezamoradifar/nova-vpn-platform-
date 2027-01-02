"""Regenerate the single-file installer from adjacent reviewed sources."""
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parent
script = (root / "exit.in").read_text()
for key, name in (("@@PROXY@@", "proxy.py"), ("@@IRAN@@", "iran.sh")):
    assert script.count(key) == 1
    script = script.replace(key, (root / name).read_text().rstrip())
subprocess.run(["bash", "-n"], input=script, text=True, check=True)
out = root / "zen443.sh"
out.write_text(script)
out.chmod(0o755)
