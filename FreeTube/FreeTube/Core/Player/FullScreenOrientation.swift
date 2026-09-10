import UIKit

import OSLog

/// Rotates the interface when video goes full screen, so a wide video fills the screen sideways
/// and a vertical one stays upright.
///
/// **Why this works while the device's Orientation Lock is on.** The Control Center lock
/// suppresses *accelerometer-driven* rotation only. `UIWindowScene.requestGeometryUpdate` is an
/// explicit request from the app and is honored either way, provided the orientation is one the
/// app declares in `UISupportedInterfaceOrientations` (this target declares portrait and both
/// landscapes for iPhone) and the top view controller permits it. It is the same mechanism every
/// video app uses to go landscape on a locked phone.
@available(iOS 17.0, *)
@MainActor
enum FullScreenOrientation {
    private static let log = AppLog(subsystem: "com.tankxu", category: "FullScreenOrientation")

    /// The orientation a video of this shape belongs in, or `nil` when the size isn't known yet.
    ///
    /// `nil` means leave the interface alone. `AVPlayerItem.presentationSize` is `.zero` until the
    /// first frame's dimensions are known, and rotating on a guess would be worse than not
    /// rotating: the user would watch the phone turn the wrong way and turn back.
    ///
    /// Square video counts as portrait. It loses nothing either way, and staying put beats
    /// rotating for no visible gain.
    static func mask(forVideoSized size: CGSize) -> UIInterfaceOrientationMask? {
        guard size.width > 0, size.height > 0 else { return nil }
        return size.width > size.height ? .landscape : .portrait
    }

    /// Asks the active window scene to adopt `mask`.
    ///
    /// `.landscape` leaves the choice of left or right to the system, which reads the device's
    /// physical attitude — still available under Orientation Lock — so the picture lands the way
    /// the phone is actually being held.
    static func request(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else { return }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            Self.log.error("geometry update rejected: \(error.localizedDescription, privacy: .public)")
        }
    }
}
