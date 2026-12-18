> **Archived.** SSINCL is closed as a standalone project and this repository is read-only. It is not deleted. Please read [ARCHIVED.md](ARCHIVED.md).

# ssincl-recipes

The recipe tree of **SSINCL** (SSINCL Is Not Clear Linux), maintained by
Smech Labs. Every package SSINCL builds has its recipe here, in one
repository. These are **Ur recipes** (The Ur Project's `recipe.toml` format),
not Alpine aports (`APKBUILD`) recipes. The name `SmechPorts` belongs to SmechMobile.

## Layout

Everything is in **one suite, `rolling`**: every recipe is a directory
`rolling/<name>/` holding `recipe.toml` and an optional `patches/`, and
`registry.toml` lists each one (`[[recipe]] path = "rolling/<name>"`).

The tooling does not depend on this exact shape. The Ur fork's
`registry-layout` crate finds a recipe by its `registry.toml` path first,
then under `recipes_dir`, then by searching the tree for
`<name>/recipe.toml`, so recipes can be grouped into subdirectories
(`rolling/kde/kwin/`) without changing any tool.

New recipes are reviewed through merge requests on this repository.
Packages built from them reach users through the package channels:
`rolling-testing` first, then `rolling` after a short staging period.

## Recipe format

Recipes use The Ur Project's `recipe.toml` format, as read by Ur's
`autobuilder-core`:

- `[recipe]`: name, version, release, description, homepage,
  `license_hint` (SPDX), summary.
- `[[source]]`: URL and sha256 of each source.
- `[[patch]]`: patch file, strip level and stage.
- `[build_deps]`, `[deps]`: build-time and extra runtime dependencies,
  including per-subpackage requirements.
- `[probes]`, `[build]`, `[check]`, `[env]`: how the autobuilder detects
  and drives the build system, when the defaults are not enough.

## From recipe to package

1. The Ur autobuilder builds the recipe and splits the result into
   subpackages.
2. The `ur-spkg` adapter maps Ur's package metadata onto `.spkg` v1
   (`spkg` crate, `SPKG.md`).
3. Every source package also gets a `license` subpackage with its upstream
   license texts under `usr/share/package-licenses/<name>/`, and every
   other subpackage requires it (`SPKG.md` §10). A recipe whose texts
   cannot be found does not build.
4. Packages are signed and published to `rolling-testing`; after a short
   staging period (1 to 3 days) without regressions they are promoted to
   `rolling` unchanged.

## Licensing

All recipes and patches in this repository are licensed
**GPL-3.0-or-later** (see `LICENSE`). This covers the recipes themselves,
not the software they build; each package's own license is its
`license_hint` and ships in its `license` subpackage.

Every file's license grant and copyright notice is recorded in
`LICENSES.tsv`. Add a row for every new file.

## Credits

The recipe format, the autobuilder and the first recipes in `rolling/`
come from **The Ur Project** by **Auke Kok**, licensed GPL-3.0-or-later.
Imported recipes keep their original git history and authorship.
ssincl-recipes is an independent recipe tree and is not affiliated with The Ur
Project.
