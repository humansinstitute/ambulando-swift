#!/usr/bin/env python3
"""Package the reviewed Mac tracker assets; no network or private tracker content."""
from pathlib import Path
root = Path(__file__).resolve().parents[1]
source = root / 'shared/daily-metrics-record'
html = (source / 'index.html').read_text()
html = html.replace('<link rel="stylesheet" href="style.css">', '<style>' + (source / 'style.css').read_text() + '</style>')
for name in ['model', 'app']:
    html = html.replace(f'<script src="{name}.js"></script>', '<script>' + (source / f'{name}.js').read_text().replace('</script', '<\\/script') + '</script>')
(root / 'Ambulando/Resources/daily-metrics-record.html').write_text(html)
