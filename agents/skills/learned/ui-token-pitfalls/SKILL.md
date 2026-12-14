---
name: ui-token-pitfalls
description: "Use when replacing hardcoded colours with semantic theme tokens (bg-card, bg-muted, text-foreground, ...) in a frontend. Avoids the visual mistakes that cost fix rounds and runs the issue's grep after every change."
metadata:
  lesson_id: "ui-token-pitfalls"
  origin: "mm-2026-12-14-fix-rounds"
  pattern: "fix-rounds"
  target_metric: "fix_rounds"
---

# Semantic colour tokens: what the reviewer keeps finding

8 of 18 token-migration PRs in mesh-manager (2026-12-14) needed a fix round for these mistakes. Check them while you edit.

1. **Modal scrim**: use `bg-black/50` (mark it `// palette-allow: modal scrim` when the issue forbids palette classes). `bg-foreground/50` is a light veil in the dark theme and `bg-background/80` does not dim the page in the light theme.
2. **Skeletons and placeholders**: never the same token as the container they sit in (`bg-muted` on `bg-muted` is invisible). Pick a different tone.
3. **Selected vs hover**: a selected row must not look like a hovered one. If both were distinct colours before, keep two distinct tokens (e.g. `bg-primary/10` selected, `hover:bg-accent` hover).
4. **Categories and severities** that were distinct colours (a purple badge, critical vs high) must stay distinguishable after the swap; do not collapse them into one token.
5. **QR codes and images with a fixed white background** keep their white quiet zone (`bg-white` with a `// palette-allow` note), also in the dark theme.
6. **Form fields** take `border-input`, not `border-border`; chart colours that follow the theme come from the tokens, not from a `palette-allow` and an `isDark` switch.
7. **After every change, including a fix round**, run the issue's `rg` command from its acceptance criteria and the palette ratchet test, and fix every hit before you hand off (a leftover `purple-*`, `border-border` on an input; a `bg-black/50` scrim with its `palette-allow` note is allowed, rule 1). A second round that reintroduces the same hit counts as a failed fix.
