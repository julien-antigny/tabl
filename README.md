# tabl

Read tabular data without friction.

Open a large CSV file and get to the data right away: no import wizard, no waiting, no spreadsheet freezing on millions of rows.

> Early stage: a command line to explore CSV files and a cache, and an experimental graphical interface.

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

$ tabl import sales.csv sales.tabl
1200000 rows, 8 columns imported into sales.tabl

$ tabl page sales.tabl 40 20
city    age    …
rows 40 to 59 of 1200000
```

## Supported files

CSV files separated by commas or semicolons, with quoted values (including line breaks) and an optional UTF-8 BOM.

## Contributing

See [CONVENTIONS.md](CONVENTIONS.md).
