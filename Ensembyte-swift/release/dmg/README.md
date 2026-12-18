# Ensembyte installer (DMG) window styling

The Finder window users see when they open an Ensembyte DMG is styled by three
pre-baked assets in this directory. `scripts/package_dmg.sh` stages them
into every release DMG; nothing here runs at release time.

| Asset | Staged as | Purpose |
| --- | --- | --- |
| `installer-background.tiff` | `/.background.tiff` | HiDPI (1x+2x) window background |
| `installer-DS_Store.base64` | `/.DS_Store` (decoded) | Window geometry, icon positions, background wiring; kept as base64 text so git and reviews treat it as source rather than an opaque binary |
| built app's `AppIcon.icns` | `/.VolumeIcon.icns` | Mounted-volume icon (copied from the app at package time, so it always matches the shipped icon) |

## Load-bearing invariants

The baked `.DS_Store` references things **by name**. If any of these change,
the styling silently breaks (Finder falls back to a default window), so keep
them in lockstep:

- Volume name must stay `Ensembyte` (the background image alias stores it).
- The background must be staged at exactly `/.background.tiff`.
- The app must be `Ensembyte.app` and the symlink `Applications` (their icon
  positions are keyed by those names).
- Window content is 660x370 with icon centers at (165, 208) and (495, 208),
  matching the artwork; `WindowBounds` is 660x398 to account for the titlebar.

The `.DS_Store` was baked against a throwaway volume, so the alias inside it
carries that volume's creation date. Finder resolves background aliases by
volume name + path, so it keeps working for every future DMG.

The glass loop uses one closed path so its shadow has no visible end caps.
The subtitle gives the drag instruction. Keep the crossing free of arrows.
The artwork and preview omit filename labels and plates. Finder controls the
live filenames below the draggable icons. Keep the preview separate from the
TIFF so the package never contains duplicate icons.

## Changing the design

1. Edit `generate_installer_background.swift` (all layout constants live at the
   top) and render:

   ```bash
   swift release/dmg/generate_installer_background.swift /tmp/dmg-art "/Applications/Ensembyte.app/Contents/Resources/AppIcon.icns"
   open /tmp/dmg-art/preview-mock.png   # judge the design with icons composited
   tiffutil -cathidpicheck /tmp/dmg-art/installer-background.png \
       /tmp/dmg-art/installer-background@2x.png \
       -out release/dmg/installer-background.tiff
   swift release/dmg/test_installer_background.swift release/dmg/installer-background.tiff /tmp/dmg-art/preview-mock.png
   ```

2. Only if geometry changed (window size, icon positions, icon size, or any
   renamed path): re-bake the `.DS_Store` with [dmgbuild](https://pypi.org/project/dmgbuild/),
   keeping `dmgbuild_settings.py` in sync with the new constants first. Eject
   any mounted `Ensembyte` volume before baking: otherwise the bake volume
   mounts as `Ensembyte 1` and the alias records that name (check with
   `base64 -d < release/dmg/installer-DS_Store.base64 | strings | grep Volumes`,
   which must print `/Volumes/Ensembyte`; `package_dmg.sh` refuses an asset
   that fails this check):

   ```bash
   python3 -m venv /tmp/dmgvenv && /tmp/dmgvenv/bin/pip install dmgbuild
   rm -rf /tmp/dmgbake && mkdir -p "/tmp/dmgbake/stub/Ensembyte.app/Contents/MacOS"
   cp release/dmg/dmgbuild_settings.py release/dmg/installer-background.tiff /tmp/dmgbake/
   /tmp/dmgvenv/bin/dmgbuild -s /tmp/dmgbake/dmgbuild_settings.py \
       -D here=/tmp/dmgbake "Ensembyte" /tmp/dmgbake/baked.dmg
   mkdir -p /tmp/dmgbake/mnt && hdiutil attach -nobrowse -readonly -mountpoint /tmp/dmgbake/mnt /tmp/dmgbake/baked.dmg
   base64 -b 76 < /tmp/dmgbake/mnt/.DS_Store > release/dmg/installer-DS_Store.base64
   hdiutil detach /tmp/dmgbake/mnt
   ```

3. Verify by packaging a build with `scripts/package_dmg.sh --app "/Applications/Ensembyte.app" --output /tmp/ensembyte.dmg`.
