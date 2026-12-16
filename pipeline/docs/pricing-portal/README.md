# Token pricing portal (prototype)

Clickable prototype of the token pricing portal: the price calculator, the price list, and the Preparer and Approver sign-off.

[Open the portal](/docs/pricing-portal/index.html ':ignore :target=_blank') (the link works in the rendered docs, not on GitHub)

From a checkout, `docs/serve.sh` serves it at `http://127.0.0.1:8000/docs/pricing-portal/index.html`.

- `index.html` — the prototype page (design-canvas source).
- `support.js` — the design-canvas runtime the page loads. Keep it next to `index.html`.

It opens on the price list for Gemma 4 31B-it, priced from the benchmark runs of 10 and 11 December 2026 (tiered CPU KV + EPP on one g4-standard-384). Those runs' stages are built into the page, and the calculator works the prices out from them. The price list follows the approved layout in the repository's `docs/superpowers/designs/2026-12-16-price-list/` and shows the Standard tier. The approved version listed on the calculator page is a sample record: nobody signed it off.

It runs without a backend. Sign-in is a mock, and nothing is saved. The only outside request is Google Fonts; without a connection the text uses a system font.

This is a prototype, not the service. The design is in the repository's `docs/superpowers/specs/2026-12-15-token-pricing-design.md`. Live canvas: https://claude.ai/artifact/Qi6221xwdgKoEPmQBTyWAT
