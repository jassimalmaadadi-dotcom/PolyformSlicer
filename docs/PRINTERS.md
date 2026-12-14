# Printers in the local connectivity candidate

## What changes for an existing installation

Keep the same Slicer installation, Companion installation and operating system account. Updating in place uses the existing printer, device pairings, saved credentials, certificate, remote route and job history. Neither the update nor a connection check requires a pairing code. Do not reset or sign out to update. Missing, explicitly revoked or inaccessible credentials still need recovery.

On iPad, **Printers** shows the selected printer, its connection and the setup it reports. Slicer uses verified printer and nozzle settings and loaded AMS materials and colors automatically. Changing a printer or opening a project can update the current project. The printer itself is unchanged. The print dialog separately checks that the particular job is safe to send.

A missing or conflicting report can't authorize settings. Unsupported materials and ambiguous tool assignments stay unresolved. If a material mapping needs attention, check the loaded spools in Printers. Undo remains available for project changes.

## Choosing a color

1. Pick the printer once. Its live report supplies the model, compatible installed nozzle size, flow and loaded spools. You can stay in Prepare. Opening Printers is optional.
2. For a new project, look at the colored rows under **Printer & filaments**. For an existing project, the colors already assigned to parts and painted regions keep their row numbers. Slicer matches the used rows first, including supports. It compares compatible materials before choosing a close color and considers transparency.
3. To change a suggestion, open the filament menu in Prepare and choose a loaded slot by its swatch and label. This selects the spool material and color together. Picking a custom project color changes the project only. **Undo** restores the previous setup, and the same report will respect that choice.
4. Check **Filament mapping** at Print. This is where you can choose a different physical spool for the job. A similar color alone cannot authorize a material or nozzle change. If no suitable spool is verified, Slicer keeps the unmatched row for review.

When fewer compatible spools are loaded than the number of colors in the project, more than one material row may use the same physical spool. For example, three PLA colors can all appear green if the only compatible tray contains green PLA. The rows remain separate, so you can change them individually. Check the preview before sending the job. Hardware that requires distinct feeds keeps those assignments separate.

For a printer offering several supported sizes, Slicer prefers the current project size when installed, then 0.4 mm when installed, then the smallest compatible reported size. A deliberately mixed-size project keeps its existing tool assignments. While a print review or slice is active, new settings wait until it is safe to update the project.

When opening an older 3MF, Slicer can recognize a stock machine profile and use the selected printer’s current machine commands. It preserves verified project edits. When the source machine is customized or filament settings cannot be transferred reliably, it keeps the project as saved and explains the conflict.

## Getting connected

- On the printer’s network, add the printer and enter its LAN access code. If discovery fails, use the manual option. Firmware settings and local-control support vary by printer.
- For access away from home, set up Companion on a Mac or Windows PC on the printer’s network. Pair each new phone or tablet on that network. Keep Companion running and the computer awake. A saved pairing, a live connection and permission to start a particular print are separate checks.
- At home Slicer can connect directly. Offline slicing and export to Files or USB on iPad need no pairing.
- For a second printer, use **Add printer**. Keep Slicer open so Companion can see the saved printer. Enable printing and files for that printer on the computer. A printer previously used only for monitoring needs its own verified LAN access code on the computer. This leaves the first printer and paired devices in place. Replacing the main printer is a different, explicitly confirmed action.
- If the address changes, look up the saved printer by its verified serial number. Check the proposed address before saving. A remote route bound to the old address may need an explicit address update at home. Slicer never redirects an existing job to a different printer.

## Recovery

An upload does not confirm a print start. If a reply is lost, check the original job and the printer before sending anything else. A pending check cannot move to another printer. If a mobile installation has been lost, use the local desktop recovery prompt only after checking what happened at the printer. Settling the record does not send another command.

Unverified model, firmware, nozzle or material combinations stay unavailable for the affected action. Supported operations can differ by family and firmware. The software tests use generated packages and synthetic printer reports. They do not establish physical compatibility with every firmware or accessory combination.

## Bambu Studio reference

The matching reference is Bambu Studio 2.9.2.65, commit `7aff212e8ab491fb29065973e65de5e5fe0918b8`. It distinguishes updating the project palette from matching a sliced job to physical AMS slots. See [Bambu’s AMS guide](https://wiki.bambulab.com/en/software/bambu-studio/use-ams-on-bambu-studio) and the [Prepare entry point](https://github.com/bambulab/BambuStudio/blob/7aff212e8ab491fb29065973e65de5e5fe0918b8/src/slic3r/GUI/Plater.cpp#L7730-L7748).

- For an untouched empty project, build the palette from known loaded trays in order.
- For a populated project, follow [Bambu’s mapping approach](https://github.com/bambulab/BambuStudio/blob/7aff212e8ab491fb29065973e65de5e5fe0918b8/src/slic3r/GUI/SyncAmsDialog.cpp#L790-L859). Keep the existing material indices, match them against compatible loaded spools and retain unmapped rows. A paint assignment stays attached to the same material index. [Bambu’s standard tray matcher](https://github.com/bambulab/BambuStudio/blob/7aff212e8ab491fb29065973e65de5e5fe0918b8/src/slic3r/GUI/DeviceCore/DevMapping.cpp#L397-L498) can reuse a compatible tray when the distinct choices are exhausted.
- At Print, the source is the sliced job. The target is a physical tray. See [Bambu’s matching logic](https://github.com/bambulab/BambuStudio/blob/7aff212e8ab491fb29065973e65de5e5fe0918b8/src/slic3r/GUI/DeviceCore/DevMapping.cpp#L645-L765). Printer, material, nozzle, flow, feed and firmware restrictions still apply.

Polyform applies eligible changes automatically. It does not reproduce the desktop confirmation dialog. It retains explicit project edits when a change would lose them and keeps physical safety checks in place when metadata is insufficient.
