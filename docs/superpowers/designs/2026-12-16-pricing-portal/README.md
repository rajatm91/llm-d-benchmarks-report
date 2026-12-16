# Token Factory pricing portal prototype (offline copy)

Clickable prototype of the pricing portal: the price calculator, the price list, and the Preparer and Approver sign-off.

Live canvas: https://claude.ai/artifact/Qi6221xwdgKoEPmQBTyWAT

- `index.html` — the prototype page (design-canvas source).
- `support.js` — the design-canvas runtime the page loads. Keep it next to `index.html`.

Open it:

```bash
cd docs/superpowers/designs/2026-12-16-pricing-portal && python3 -m http.server 8766
# then http://127.0.0.1:8766/
```

It runs without a backend. The numbers are sample data built into the page, sign-in is a mock, and nothing is saved. The only outside request is Google Fonts; without a connection the text uses a system font.

This is a prototype, not the service. The spec is `docs/superpowers/specs/2026-12-15-token-pricing-design.md`.
