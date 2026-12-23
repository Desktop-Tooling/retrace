# Retrace

Retrace is a Windows background tool that repairs stale MRU and recent-file references after folders are renamed, for example when `<hive>\github.com\...` becomes `<hive>\github\...`.

It is written in D and uses Dew/DUI for the window and tgc as the default garbage collector.

## What it reads

- Registry MRU lists, copied with `reg export`: Explorer `RecentDocs`, `TypedPaths`, `RunMRU`, `ComDlg32` (`OpenSavePidlMRU`, `LastVisitedPidlMRU`), and app MRU keys whose key name contains `MRU` (for example Office File MRU and Place MRU).
- Explorer recent shortcuts (`%APPDATA%\Microsoft\Windows\Recent\*.lnk`) and jump lists (automatic and custom destinations).
- CLI history: PSReadLine history files, `.bash_history`, and nushell history.
- App recent lists: VS Code family `storage.json`, `workspace.json`, and `state.vscdb` (Code, Cursor, Antigravity, Windsurf).

## Safety

- `retrace snapshot` copies the stores into an offline folder. Sources are only read (`reg export` and file copies).
- `scan`, `run` and `daemon` work only on that snapshot. Nothing writes to the live profile or registry.
- Dry-run is the default. `--apply` writes only inside the snapshot.
- State databases larger than 512 MB are listed as skipped and are neither scanned nor rewritten, so a background batch is not stalled by a multi-GB database.

## Queue

Stale references become jobs. Each background tick processes one batch (15 by default, meant to be 10-20). When an MRU entry is polled, `--poll <path>` (or Simulate poll in the window) moves that entry and everything in its subtree to the front of the queue.

## Commands

```
retrace snapshot --snapshot <dir>
retrace scan  --snapshot <dir> --map <old> <new>
retrace run   --snapshot <dir> --map <old> <new> [--batch 15] [--max-batches N] [--poll <path>] [--apply]
retrace daemon --snapshot <dir> --map <old> <new> [--apply]
retrace-gui gui
```

The window runs Copy snapshot, Scan, batch processing and poll reprioritization on a worker thread, so it stays responsive while a large snapshot is scanned. The status row shows a running indicator, and the Queued and Updated counts update after each batch.

Build the window with `dub build -c windowed` (set `VELLO_BRIDGE_DIR` to the vello_bridge release folder). `RETRACE_SNAPSHOT` sets the snapshot folder shown in the window.

## Logo

`assets/icons/retrace-mark.svg` (app tile), `retrace-glyph.svg` and `retrace-glyph-mono.svg`.

`assets/icons/retrace.ico` holds 16, 24, 32, 48, 64, 128 and 256 px frames (the glyph for 16 and 24 px, the tile from 32 px up). `retrace.rc` and `retrace.res` embed it in `retrace.exe` and `retrace-gui.exe` as the exe icon (resource ID 1) and the `GLFW_ICON` window-class icon. The window also sets its own title-bar and taskbar icon at startup. Regenerate the icon and resource with `pwsh tools/make-icon.ps1` (needs Inkscape, ImageMagick and the Windows SDK `rc.exe`).
