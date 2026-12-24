# Bench

Times ClipBubble's own code on made-up history: the database, search as you type, Quick Search, History, thumbnails, capture,
the editor, reading pictures, sync and the agent tools. It has its own temporary data folder, preferences and pasteboards, and
keeps its windows off the screen, so it never touches your real history.

```sh
./bench.sh                                      # everything, with 300, 3,000 and 20,000 items
./bench.sh model history --sizes=300            # only some of it
```

The sections are `memory`, `store`, `model`, `panel`, `history`, `thumbs`, `capture`, `editor-open`, `editor-draw`,
`editor-export`, `backdrops`, `vision`, `sync` and `mcp`.

## Comparing two versions

```sh
git worktree add ../older main                  # any other checkout works too
APP=../older ./bench.sh panel --instructions --json=.build/before.json
./bench.sh panel --instructions --json=.build/after.json
./Bench/compare.py .build/before.json .build/after.json
```

`--instructions` counts what the main thread does, in millions of instructions, instead of milliseconds. A busy Mac makes
everything take two or three times longer, but it doesn't change what there is to do, so the counts repeat to within 3%.
About 10 million is a millisecond on an M-series Mac. `editor-export` and `backdrops` count the whole program, since macOS
spreads that work over several threads. Rows that wait for something, such as a window or another process, stay in `ms`.

Without it, run the two one after the other on a Mac that's plugged in and otherwise idle, twice, and compare medians.
Anything under about 10% is noise.

## Other options

- `--screen` puts the editor's window on the real display, almost clear, where macOS draws it as it would any other. Only
  this shows missed frames. Don't use it while someone is working on the Mac.
- `--drag=typing` repeats one thing for a few seconds, for a profiler. `editor-draw` takes the name of a drag; `panel` takes
  `typing`, `arrows` or `settling`; `history` takes `typing` or `arrows` with `list-` or `grid-` in front.

"Main thread held" is the longest single stretch in which the app couldn't draw or take a key press. "Results shown" is how
long after the key press the new rows were there.
