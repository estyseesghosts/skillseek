# skillseek

![skillseek](skillseek.webp)

skillseek finds the instruction and skill files scattered across a disk and
lets you edit every identical copy of one file in a single editor session.

It scans a root directory for `AGENTS.md` and `CLAUDE.md` files, and for
`SKILL.md` files that sit exactly at `skills/<name>/SKILL.md`. Matches are
shown as a directory tree and hashed. Files sharing a basename and a hash form
a group; editing one member writes the saved contents to the rest.

## Build

Requires Zig 0.17.1 and a POSIX terminal.

```shell
$ zig build -Doptimize=ReleaseFast
```

The binary lands in `zig-out/bin/skillseek`.

## Run

```shell
$ skillseek [root]
```

`root` defaults to the current directory. Repository metadata directories and
build caches, including `.git`, `.jj`, `.hg`, `.svn`, `.cache`, `.zig-cache`,
`.venv`, `.cargo`, `.rustup`, `node_modules`, `target` and `__pycache__`, are
pruned. Symbolic links are not followed, and unreadable directories are
counted as skipped instead of aborting the scan.

Every directory starts collapsed. Files that are identical (same name and
hash) are listed once with a copy count (`x3`); editing that row updates all
of them.

## CLI

Agents can drive skillseek without a terminal. Every command scans the same
files, accepts several roots (defaulting to `.`), merges them, and drops
duplicate paths from overlapping roots. Data goes to stdout and diagnostics
go to stderr. Human-readable output is the default.

```shell
$ skillseek list [--json] [roots...]
$ skillseek groups [--json] [roots...]
$ skillseek status [roots...]
$ skillseek sync <path> [--dry-run] [roots...]
```

A directory named like a subcommand needs `./list` so the TUI opens it
instead of running the command.

### list

`skillseek list [--json] [roots...]` prints one absolute path per line,
ordered by path. With `--json` it prints the canonical JSON document described
below.

### groups

`skillseek groups [--json] [roots...]` prints each group as a block: basename,
digest and copy count on the first line, then one indented path per member.
Blocks are separated by a blank line. With `--json` it prints the same
canonical document as `list --json`.

### status

`skillseek status [roots...]` reports drift: names whose copies split across
more than one digest. Each version is listed with its digest and paths. It
exits 0 when every name agrees and 2 when drift is found, which makes it a
plain polling command for agents. There is no `--json` flag; use
`groups --json` when you need machine-readable drift state.

### sync

`skillseek sync <path> [--dry-run] [roots...]` reads `<path>` fresh from disk
and writes its contents to every scanned copy with the same basename that had
the same digest during the scan. A copy that changed on disk since the scan is
skipped instead of clobbered. `--dry-run` prints what would change without
writing anything. The command exits 0 when it synced copies or had nothing to
do, and 1 when the path is not a scanned target, a copy failed or diverged, or
an option is invalid.

### JSON output

Both `list --json` and `groups --json` emit the same document, so agents can
share one parser.

```json
{
  "roots": ["/home/terezi/workdir"],
  "skipped": 0,
  "files": [
    {
      "path": "/home/terezi/workdir/AGENTS.md",
      "name": "AGENTS.md",
      "digest": "b3f0...",
      "group": 0
    }
  ],
  "groups": [
    {
      "name": "AGENTS.md",
      "digest": "b3f0...",
      "count": 1
    }
  ]
}
```

The example shortens the digest for readability; real output uses the full
64-character lowercase hexadecimal string. `files[].group` indexes into
`groups`, and `roots` records the roots as given on the command line.

Usage errors exit 1. `--help` works on the top level and on every subcommand.

## Keys

*   `j` / `k` or the arrow keys move the selection.
*   `Enter` opens a file in the editor, or folds a directory open or shut.
*   `h` / `l` or the left and right arrows fold and unfold a directory.
*   `g` / `G` jump to the first or last row.
*   `r` rescans the root.
*   `q` or `Ctrl-C` quits.

## Editor and syncing

The editor comes from `$VISUAL`, then `$EDITOR`, split like a shell command,
so `code --wait` works. Point it at a command that blocks until the file is
closed.

When the editor exits successfully, skillseek hashes the edited file again.
Every file with the same basename and the same pre-edit hash is replaced with
the new contents, atomically, one rename per file. Files with identical
contents but a different name are left alone, and a nonzero editor exit
propagates nothing. `skillseek sync` applies the same rule without opening an
editor.

## Test

```shell
$ zig build test
$ zig build fmt
```

## License

skillseek is free software, licensed under the GNU General Public License,
version 3. The full text is in [LICENSE.md](LICENSE.md).
