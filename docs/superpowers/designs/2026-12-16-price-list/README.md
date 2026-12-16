# Token Factory price list design

Public price page for the internal token factory: one price per model, in ₹ per 1M tokens (input, cached input, output).

Live canvas: https://claude.ai/artifact/Ei5BecyANyn2oyLiFoKL9W

- `Main.dc.html` — single-model page (Gemma 4 31B-it, Standard tier prices ₹3.12 / ₹0.32 / ₹12.47).
- `Many.dc.html` — same page with several models. Only the Gemma 4 31B-it row is real; the other rows carry made-up prices and an "Example" badge.
- `canvas.json` — board layout for the design canvas.

The `.dc.html` files are design-canvas sources, not production pages. The service's price list (`pricing/static/`) should follow this layout.
