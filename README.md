# tern-focus-widen

**The column you work in gets the room. The others step aside.**

![Four columns in a Tern tab: focus moves from the first column to the second, third and fourth and back, and the focused column widens each time while the one it left narrows](docs/focus-widen.gif)

A [Tern](https://stencil.so/tern) plugin. In a tab with four or more side-by-side columns, the focused column gets twice the width of each other column, never more than half the row. Move focus and the widths follow, with Tern's own glide. Columns whose width doesn't change keep it exactly, so the programs in them are not resized.

Tabs with two or three panes, below the threshold, are kept even instead: they get equal widths whenever a pane opens or closes, unless you dragged a divider by hand. Tabs holding a plugin block are skipped.

## Install

```sh
tern plugin install github.com/materemias/tern-focus-widen
```

It turns on at once. Update later with the same command plus `--force`.

## Use

The **Focus widen** widget shows the column threshold and the focus width, `4+ · 2.00×` by default, or `Off`. Its card has − and + buttons for both:

- **Min columns:** how many side-by-side columns a row needs before the focused one widens, 2 or more.
- **Focus width:** how many times wider the focused column is than each other column, from 1× to 4× in steps of 0.25.

The focus width and the on/off switch are also in the command palette:

| Command | What it does |
|---|---|
| Focus widen: Toggle | Turns the plugin off, evening the current tab, or back on. |
| Focus widen: Wider focused column | Adds 0.25× to the focus width. |
| Focus widen: Narrower focused column | Takes 0.25× from the focus width. |
| Focus widen: Even tab | Evens the current tab and clears a hand drag, so auto-even applies to it again. |

Settings are kept in the plugin's store and survive restarts.

## How it lays out a row

- The focused column gets its share of the row, the other columns one share each. With four or more columns, the focused one never takes more than half the row.
- Panes stacked on top of each other count as one column.
- A column holding only a plugin block, such as an agents dashboard, keeps its width and doesn't count toward the threshold.
- Rows inside rows work too: the plugin widens the outermost row around the focused pane that has enough columns.
- A divider dragged by hand stays where you left it until focus moves to another pane or a pane opens or closes.
- A zoomed tab is left alone.

## Limits

- Only columns widen. Panes stacked in a column keep their heights.
- A row whose columns hold stacked panes, and whose dividers no single pane can move, is left as it is.
- When the focused column changes, the two panes whose width changes get a new size, so the programs in them redraw. The pane giving up width sometimes gets a second size, one column narrower, as the glide ends.
- If Tern misses a focus event, the plugin notices within 150 ms.

Tested with Tern 1.0.1.

MIT.
