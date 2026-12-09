# tabl

Read tabular data without friction.

Open a large CSV file and get to the data right away: no import wizard, no waiting, no spreadsheet freezing on millions of rows.

> Early stage: a command line to explore CSV files, and an experimental graphical interface.

## Build

Requires [Zig](https://ziglang.org) 0.17.1.

```sh
zig build       # cli
zig build gui   # graphical interface
zig build test
```

## Usage

```sh
$ tabl preview sales.csv 3
city      age    …
Paris     34     …
Nantes    27     …
Lille     41     …

$ tabl scan sales.csv
1200000 rows, 8 columns

$ tabl page sales.csv 40 20
city    age    …
rows 40 to 59 of 1200000
```

`page` imports the file into a cache the first time, then reads from it until the file changes. Caches are kept in `$XDG_CACHE_HOME/tabl/caches`, or `~/.cache/tabl/caches` by default. `tabl cache list` shows them, with the room they take, and `tabl cache delete <id>` removes one.

Its options, such as `--decimal-comma`, change what the cache holds: the file is imported again when they change. Run `tabl` alone to list them.

## Supported files

CSV files separated by commas or semicolons, with quoted values (including line breaks) and an optional UTF-8 BOM.

## Contributing

See [CONVENTIONS.md](CONVENTIONS.md).
