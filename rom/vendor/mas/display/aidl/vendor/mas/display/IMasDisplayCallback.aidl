/*
 * Mac Android Subsystem - Callback interface delivering host control packets
 * (OPEN_WINDOW, RESIZE_WINDOW, INJECT_*, UHID_*, SET_CLIPBOARD, etc.) from
 * `vendor.mas.display@1.0-service` to `mas-windowd`.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package vendor.mas.display;

@VintfStability
oneway interface IMasDisplayCallback {
    /** Delivers a complete framed MASDisplayPacket received from the macOS host. */
    void onHostPacket(in byte[] packet);

    /** Notifies `mas-windowd` that the macOS host disconnected (tear down displays). */
    void onHostDisconnected();
}
