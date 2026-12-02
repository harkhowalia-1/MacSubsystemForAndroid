// Mac Android Subsystem - Common control protocol adopted by both
// `MASDisplaySession` (raw SHM + mas-windowd) and `ScrcpySession` (fallback).
//
// Keeps `AndroidDisplayView` and `GamepadBridge` completely transport-agnostic.
//
// Licensed under the GNU General Public License v3 or later.

import Foundation

enum AndroidTouchAction: UInt8, Sendable {
    case down = 0
    case up = 1
    case move = 2
    case hoverMove = 7

    static let pointerMouse: UInt64 = 0xFFFF_FFFF_FFFF_FFFF
}

enum AndroidKeyAction: UInt8, Sendable {
    case down = 0
    case up = 1
}

protocol AndroidWindowSession: AnyObject, Sendable {
    func stop()
    func injectKey(_ action: AndroidKeyAction, keycode: Int32, repeat count: Int32, metaState: Int32)
    func injectText(_ text: String)
    func injectTouch(_ action: AndroidTouchAction, x: Int, y: Int, pointer: UInt64,
                     pressure: Float, actionButton: UInt32, buttons: UInt32)
    func injectScroll(x: Int, y: Int, hScroll: Float, vScroll: Float, buttons: UInt32)
    func backOrScreenOn(_ action: AndroidKeyAction)
    func requestCopy(cut: Bool)
    func setClipboard(_ text: String, paste: Bool)
    func startApp(_ name: String)
    func resetVideo()
    func uhidCreate(id: UInt16, vendorID: UInt16, productID: UInt16, name: String, reportDescriptor: Data)
    func uhidInput(id: UInt16, report: Data)
    func uhidDestroy(id: UInt16)
    func resizeDisplay(width: Int, height: Int)
}

extension AndroidWindowSession {
    func injectKey(_ action: AndroidKeyAction, keycode: Int32, repeat count: Int32 = 0, metaState: Int32 = 0) {
        injectKey(action, keycode: keycode, repeat: count, metaState: metaState)
    }

    func injectTouch(_ action: AndroidTouchAction, x: Int, y: Int,
                     pointer: UInt64 = AndroidTouchAction.pointerMouse,
                     pressure: Float = 1, actionButton: UInt32 = 0, buttons: UInt32 = 0) {
        injectTouch(action, x: x, y: y, pointer: pointer, pressure: pressure,
                    actionButton: actionButton, buttons: buttons)
    }

    func injectScroll(x: Int, y: Int, hScroll: Float, vScroll: Float, buttons: UInt32 = 0) {
        injectScroll(x: x, y: y, hScroll: hScroll, vScroll: vScroll, buttons: buttons)
    }

    func requestCopy(cut: Bool = false) {
        requestCopy(cut: cut)
    }
}
