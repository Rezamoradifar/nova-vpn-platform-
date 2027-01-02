"""Reproduce the standalone exit installer using only the tracked templates."""
from pathlib import Path
src = Path(__file__).resolve().parent
script = (src/'exit.in').read_text(encoding='utf8')
for slot, name in (('SERVER', 'server.py'), ('PANEL', 'panel.html')):
    marker = '@@'+slot+'@@\n'
    assert script.count(marker) == 1
    script = script.replace(marker, (src/name).read_text(encoding='utf8').rstrip()+'\n')
(src/'exit.sh').write_text(script, encoding='utf8')
