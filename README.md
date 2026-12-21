<p align="center">
  <img src="docs/tern-focus-widen.png" alt="tern-focus-widen gives your focus room: four ink-wash terns on a line, the second spreading its wings while the others lean aside" width="320">
</p>

# tern-focus-widen

**The column you work in gets the room. The others step aside.**

![Four omp agents side by side in Tern: a click on each moves the extra width to it; then the Focus widen widget's card in the widget bar raises the focus width from 2× to 2.5× and the focused agent widens](docs/focus-widen.gif)

[Watch the MP4](docs/focus-widen.mp4)

A [Tern](https://stencil.so/tern) plugin. In a tab with four or more side-by-side columns, the focused column gets twice the width of each other column, never more than half the row. Move focus and the widths follow, with Tern's own glide. Columns whose width doesn't change keep it exactly, so the programs in them are not resized.

**Configure it from Tern's widget bar.** The Focus widen widget shows the current setting, `4+ · 2.00×`; click it and its − and + buttons change how many columns turn it on and how wide the focused one gets. Each click applies at once.

Tabs with two or three panes, below the threshold, are kept even instead: they get equal widths whenever a pane opens or closes, unless you dragged a divider by hand. Tabs holding a plugin block are skipped.

## Install

```sh
tern plugin install github.com/materemias/tern-focus-widen
```

It turns on at once. Then put the widget in the widget bar: palette › **Edit widgets…** (or Settings › Appearance), and add **Focus widen**. Tern lets the user place widgets; a plugin can only offer one.

## Updates

An installed copy checks GitHub for a new release at most once a day and shows one notice per new version. Run **Focus widen: Update** from the palette to install it, or **Focus widen: What's new** to read the release notes first. On iOS the notice still appears, and you update the plugin in Tern's plugins folder in the Files app.

A copy linked with `tern plugin link` (a git checkout) never checks; update it with `git pull`.

## Configure

The **Focus widen** widget shows the column threshold and the focus width, `4+ · 2.00×` by default, or `Off`. Click it, or rest the pointer on it, and its card has − and + buttons for both:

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

## Works well with

Each of these runs fine on its own, and none needs setup for the others.

- **[Sterna](https://github.com/materemias/sterna)** puts a compact session switcher beside your Tern panes: hover over a session to read where it left off, click to jump to its pane. Its dashboard opens as a plugin block beside the focused pane, and this plugin leaves a column like that at its width.
- **[tern-awui](https://github.com/materemias/tern-awui)** is a small web app on your phone or in a browser for the omp agents running in Tern: see which one needs you, answer or steer it.
- **[omp-stretch](https://github.com/materemias/omp-stretch)** makes omp's replies arrive as short gists; click a linked phrase and its detail grows in place. Short replies fit the narrow columns beside the focused one.

## Limits

- Only columns widen. Panes stacked in a column keep their heights.
- A row whose columns hold stacked panes, and whose dividers no single pane can move, is left as it is.
- When the focused column changes, the two panes whose width changes get a new size, so the programs in them redraw. The pane giving up width sometimes gets a second size, one column narrower, as the glide ends.
- Tern has no event for a dragged divider, so the plugin checks the layout every 150 ms to tell a hand drag from its own changes.

Tested with Tern 1.0.1.

MIT.
