import CoreVideo
import Foundation
import QuartzCore

/// Shows decoded pictures as plain layer contents, for the camera window and the menu's
/// live tile. Unlike AVSampleBufferDisplayLayer there is no video renderer behind it, so
/// nothing can fail, stall or stay black after Picture in Picture, a display change or
/// hours off screen: whatever picture arrived last is the one on screen.
///
/// Only Picture in Picture still needs an AVSampleBufferDisplayLayer: AVKit takes no other.
final class PictureLayer: CALayer, @unchecked Sendable {
    private let lock = NSLock()
    /// The latest picture not yet on screen. Guarded by `lock`.
    private var pending: CVPixelBuffer?
    /// Whether a main-thread update is already on its way. Guarded by `lock`.
    private var scheduled = false

    init(gravity: CALayerContentsGravity) {
        super.init()
        contentsGravity = gravity
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Puts `picture` on screen at the main thread's next turn. Callable from any thread;
    /// when the main thread is busy, pictures that arrive meanwhile replace each other.
    func show(_ picture: CVPixelBuffer) {
        let schedule = lock.withLock {
            pending = picture
            defer { scheduled = true }
            return !scheduled
        }
        guard schedule else { return }
        DispatchQueue.main.async { [self] in
            let picture = lock.withLock {
                scheduled = false
                defer { pending = nil }
                return pending
            }
            guard let picture else { return } // cleared meanwhile
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contents = picture
            CATransaction.commit()
        }
    }

    /// Removes the picture, and any picture still on its way. Main thread.
    func clear() {
        lock.withLock { pending = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contents = nil
        CATransaction.commit()
    }
}
