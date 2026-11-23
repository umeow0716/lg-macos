# lg-macos

Looking Glass host for macOS guests: ScreenCaptureKit capture with GPU
(Metal) copies into IVSHMEM, an IVSHMEM kext, a virtual display, and
event-driven cursor updates from [NootedGreen](https://github.com/umeow0716/NootedGreen),
and direct keyboard/mouse input over LGMP (a virtual HID device, the role the
Windows IDD's input driver plays), so an unmodified Looking Glass client needs
no SPICE input or emulated USB/PS/2 devices.

`looking-glass/` is imported from [Looking Glass](https://looking-glass.io)
B7-826-236efcb1, with the macOS (Darwin) host platform added.

## License

GNU General Public License, version 2 or (at your option) any later version,
the same terms as upstream Looking Glass. See [LICENSE](LICENSE).
