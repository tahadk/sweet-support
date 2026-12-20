# sWeet-Support

Remote support app of SARL ADD TECHNOLOGY HYPERPRO, based on [RustDesk](https://github.com/rustdesk/rustdesk) (AGPL-3.0).

Changes from upstream: app name, icons, accent color, built-in server `62.171.177.127` and its public key
(see `brand/brand.env`, applied with the helpdesk kit's `apply-branding.sh`), `libs/hbb_common` vendored
instead of a submodule, and a Windows x64-only build workflow (`.github/workflows/sweet-support-windows.yml`).

Build: Actions → "sWeet-Support Windows build" → Run workflow. Installers appear in Releases → `sweet-support`.

## ATH Remote (2026-12-20)

Rebranded as **ATH Remote**, a product of ATH Technology: app name `ATH-Remote` (installed as
`ATH-Remote.exe`), ATH logo and colors (navy #283246, steel #5582A0), Windows file metadata, About page
and installer links point to ath-technology.com, and "Powered by" is hidden. The Windows build publishes
`ATH-Remote-<version>-x86_64.exe` and `.msi` to the `ath-remote` release. Same server and key as before.
