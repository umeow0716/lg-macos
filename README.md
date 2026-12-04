# lg-macos

Looking Glass host for macOS guests: ScreenCaptureKit capture with GPU
(Metal) copies into IVSHMEM, an IVSHMEM kext, a virtual display, and
event-driven cursor updates from [NootedYellow](https://github.com/umeow0716/NootedYellow),
and direct keyboard/mouse input over LGMP (a virtual HID device, the role the
Windows IDD's input driver plays), and clipboard sync over LGMP (text and
images, bridged to the general pasteboard), so an unmodified Looking Glass
client needs no SPICE input, SPICE agent, or emulated USB/PS/2 devices.

`looking-glass/` is imported from [Looking Glass](https://looking-glass.io)
B8-rc1, with the macOS (Darwin) host platform added.

## License

GNU General Public License, version 2 or (at your option) any later version,
the same terms as upstream Looking Glass. See [LICENSE](LICENSE).
