# Changelog

## Unreleased

## 0.4.0 (2026-12-27)

### Features

- Widening starts at 3 columns unless you set Min columns yourself.

## 0.3.0 (2026-12-22)

### Breaking

- Update Tern to 1.0.2 or later: on an older Tern nothing widens.

### Features

- Rows whose columns hold stacked panes widen too.
- A divider dragged by hand is noticed at once.
- An idle Tern window spends less CPU on focus widen.

## 0.2.1 (2026-12-21)

### Fixes

- Raising Min columns evens every row below it, also in tabs zoomed at the time.

## 0.2.0 (2026-12-21)

### Features

- In a tab with 4+ columns, the focused column widens and the others narrow as focus moves.
- Columns whose width doesn't change keep it exactly when focus moves.
- Tabs with 2 or 3 panes get equal widths when a pane opens or closes, unless dragged by hand.
- A widget sets the column threshold and the focus width.
- A notice says when a newer release is out, and "Focus widen: Update" installs it.
