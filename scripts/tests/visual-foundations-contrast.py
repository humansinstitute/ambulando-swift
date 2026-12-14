#!/usr/bin/env python3
"""WCAG contrast of the actual text/surface pairs used by the visual-foundations tokens (Ambulando/Theme/AmbulandoTheme.swift).
Run: python3 -I scripts/tests/visual-foundations-contrast.py   (exits 1 if any text pair is under its minimum)"""
import sys

def lum(h):
    r, g, b = [((h >> s) & 255) / 255 for s in (16, 8, 0)]
    f = lambda c: c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)

def ratio(a, b):
    la, lb = sorted((lum(a), lum(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)

# (light, dark) tokens
T = dict(
    background=(0xFFFFFF, 0x0F1011), card=(0xFFFFFF, 0x141516), canvas=(0xF7F7F8, 0x08090A), raised=(0xFFFFFF, 0x1C1C1F),
    deckPage=(0xFAFAFB, 0x0E0E10), deckBriefing=(0xF2F2F5, 0x1D1D20),
    muted=(0xF0F0F2, 0x191A1B), selectedFill=(0xE9E9ED, 0x232326), hoverFill=(0xF5F5F6, 0x1B1C1D),
    foreground=(0x1B1C1F, 0xF7F8F8), secondary=(0x45474D, 0xD0D6E0), mutedFg=(0x6B6E75, 0x8A8F98), faint=(0x72757C, 0x7A7F88),
    primaryButton=(0x6E56CF, 0x6E5BDC), white=(0xFFFFFF, 0xFFFFFF), primaryText=(0x6E56CF, 0xC6BBFF),
    accent=(0xF0EDFC, 0x24203A), accentFg=(0x5A43B8, 0xC6BBFF), monogram=(0xE4E4E8, 0x2A2B30), monogramFg=(0x3A3B40, 0xD0D1D6),
    link=(0x0B5CC7, 0x8CC4FF), destructive=(0xB42318, 0xFCA59D), destructiveBg=(0xFEECEB, 0x411710),
    success=(0x25613E, 0xA4D1B5), successBg=(0xE6F2E9, 0x203D2C), warning=(0x805400, 0xF3CF80), warningBg=(0xFFF3D6, 0x40331C),
    info=(0x215C85, 0xADD2F0), infoBg=(0xE8F1F9, 0x20384C), orange=(0xBF4D0D, 0xBF4D0D),
)
# (text, surface, minimum)
PAIRS = [
    ("foreground", "background", 4.5), ("foreground", "card", 4.5), ("foreground", "selectedFill", 4.5), ("foreground", "muted", 4.5),
    ("foreground", "deckPage", 4.5), ("secondary", "deckPage", 4.5), ("mutedFg", "deckPage", 4.5), ("primaryText", "deckPage", 4.5), ("warning", "deckPage", 4.5),
    ("foreground", "deckBriefing", 4.5), ("secondary", "deckBriefing", 4.5), ("mutedFg", "deckBriefing", 4.5), ("primaryText", "deckBriefing", 4.5),
    ("secondary", "background", 4.5), ("secondary", "selectedFill", 4.5), ("secondary", "canvas", 4.5), ("secondary", "raised", 4.5),
    ("mutedFg", "background", 4.5), ("mutedFg", "card", 4.5), ("mutedFg", "canvas", 4.5),
    ("faint", "background", 4.5), ("faint", "card", 4.5),
    ("white", "primaryButton", 4.5), ("primaryText", "background", 4.5), ("primaryText", "card", 4.5), ("primaryText", "accent", 4.5),
    ("accentFg", "accent", 4.5), ("monogramFg", "monogram", 4.5), ("link", "background", 4.5), ("link", "card", 4.5),
    ("destructive", "background", 4.5), ("destructive", "destructiveBg", 4.5), ("success", "successBg", 4.5),
    ("warning", "warningBg", 4.5), ("info", "infoBg", 4.5),
    # Content tables (Tasks, Files, Docs): row text on hover and selected fills, Rock in warning, file badges, previews.
    ("foreground", "hoverFill", 4.5), ("secondary", "hoverFill", 4.5), ("mutedFg", "hoverFill", 4.5), ("warning", "background", 4.5),
    ("warning", "hoverFill", 4.5), ("warning", "selectedFill", 4.5), ("secondary", "muted", 4.5), ("foreground", "canvas", 4.5),
    ("mutedFg", "raised", 4.5), ("white", "primaryButton", 4.5),
]
bad = 0
for fg, bg, need in PAIRS:
    for i, mode in enumerate(("light", "dark")):
        r = ratio(T[fg][i], T[bg][i])
        ok = r >= need
        bad += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {mode:5} {fg:13} on {bg:13} {r:5.2f}  (>= {need})")
# informational: pairs known not to meet 4.5
for fg, bg in (("mutedFg", "selectedFill"), ("mutedFg", "muted"), ("orange", "monogram"), ("orange", "accent")):
    print("info", " light", f"{fg} on {bg}", f"{ratio(T[fg][0], T[bg][0]):.2f}", " dark", f"{ratio(T[fg][1], T[bg][1]):.2f}")
sys.exit(1 if bad else 0)
