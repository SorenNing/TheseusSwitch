import UIKit
import QuartzCore

// Protect the QQ overlay layer from external sublayer-mask suppression when
// another switch tweak (e.g. iOS2627Anims) is loaded in the same process.
private final class TSQQOverlayLayer: CALayer {
    override var mask: CALayer? {
        get { super.mask }
        set { if newValue == nil { super.mask = nil } }
    }
}

// Instantiated only by NGQQRefreshSwitch in com.tencent.mqq. The real UISwitch
// remains visible to hit-testing and accessibility and owns all value/actions.
@objc(TSQQTheseusSwitch)
final class TSQQTheseusSwitch: UIView {
    override class var layerClass: AnyClass { TSQQOverlayLayer.self }
    private let toggle = TheseusSwitch()
    @objc var ownerIsCurrent: (() -> Bool)?
    @objc var onVisualInterrupted: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        toggle.isUserInteractionEnabled = false
        toggle.isAccessibilityElement = false
        toggle.gestureRecognizers?.forEach { toggle.removeGestureRecognizer($0) }
        toggle.qqCaptureSourceProvider = { [weak self] in self?.captureRow() }
        toggle.qqCaptureBackdropProvider = { [weak self] in self?.captureBackdrop() ?? .systemBackground }
        toggle.qqOwnerIsCurrent = { [weak self] in self?.ownerIsCurrent?() == true }
        toggle.qqOnVisualInterrupted = { [weak self] in self?.onVisualInterrupted?() }
        addSubview(toggle)
        toggle.frame = bounds
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        if toggle.frame != bounds {
            UIView.performWithoutAnimation { self.toggle.frame = self.bounds }
        }
    }

    private func captureRow() -> UIView? {
        guard let native = superview as? UISwitch else { return nil }
        var ancestor = native.superview
        var localRow: UIView?
        while let view = ancestor {
            if view is UITableViewCell || view is UICollectionViewCell { return view }
            if localRow == nil, !(view is UIScrollView),
               view.bounds.width > native.bounds.width + 16,
               view.bounds.height >= native.bounds.height {
                localRow = view
            }
            ancestor = view.superview
        }
        return localRow ?? native.window?.rootViewController?.view
    }

    private func captureBackdrop() -> UIColor {
        let row = captureRow()
        let traits = row?.traitCollection ?? traitCollection
        var ancestor = row
        while let view = ancestor {
            if let color = view.backgroundColor?.resolvedColor(with: traits), color.cgColor.alpha >= 0.95 {
                return color.withAlphaComponent(1)
            }
            if let layerBg = view.layer.backgroundColor, layerBg.alpha >= 0.95 {
                return UIColor(cgColor: layerBg).withAlphaComponent(1)
            }
            if let cell = view as? UITableViewCell,
               let bgColor = cell.backgroundView?.backgroundColor?.resolvedColor(with: traits),
               bgColor.cgColor.alpha >= 0.95 {
                return bgColor.withAlphaComponent(1)
            }
            ancestor = view.superview
        }
        return UIColor.systemBackground.resolvedColor(with: traits)
    }

    @objc(setNativeValue:) func setNativeValue(_ value: Bool) {
        toggle.synchronizeNativeValue(value)
        toggle.refreshAppearanceColors()
    }
    @objc func refreshAppearance() {
        toggle.refreshAppearanceColors()
    }
    @objc(beginNativeTouch:) func beginNativeTouch(_ point: CGPoint) {
        guard ownerIsCurrent?() == true else { return }
        toggle.qqBeginNativeTouch(at: point)
    }
    @objc(moveNativeTouch:) func moveNativeTouch(_ point: CGPoint) {
        toggle.qqMoveNativeTouch(to: point)
    }
    @objc(endNativeTouch:cancelled:) func endNativeTouch(_ value: Bool, cancelled: Bool) {
        toggle.qqEndNativeTouch(value: value, cancelled: cancelled)
    }
    @objc(replayNativeTransition:) func replayNativeTransition(_ value: Bool) {
        guard ownerIsCurrent?() == true else { return }
        toggle.replayReloadTransition(to: value)
    }
    @objc func isGlassAnimating() -> Bool { toggle.isGlassAnimating }
    @objc func didCompleteGlassTransition() -> Bool { toggle.didCompleteGlassTransition }
    @objc func currentNativeValue() -> Bool { toggle.isOn }
    @objc func cancelNativeVisual() { toggle.qqCancelNativeVisual() }
}
