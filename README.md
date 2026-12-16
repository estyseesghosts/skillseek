# skillseek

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

`root` defaults to the current directory. Repository metadata directories
(`.git`, `.jj`, `.hg`, `.svn`) are pruned, symbolic links are not followed,
and unreadable directories are counted in the header instead of aborting the
scan.

Every directory starts collapsed. Files that are identical (same name and
hash) are listed once with a copy count (`x3`); editing that row updates all
of them.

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
propagates nothing.

## Test

```shell
$ zig build test
$ zig build fmt
```
