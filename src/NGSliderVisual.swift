import UIKit

// Native UISlider stays visible to hit testing and owns tracking and values.
// Keep this visual peer non-interactive and out of the accessibility tree.
@objc(NGSliderVisual)
final class NGSliderVisual: UIView {
    let slider = TheseusSlider()
    weak var source: UISlider?
    private var hostedTint: UIColor?
    @objc private(set) var tracking = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        slider.externalHostCapture = true
        slider.isUserInteractionEnabled = false
        slider.isAccessibilityElement = false
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.lineSize = 4
        slider.trackCornerRadius = 2
        slider.knobSize = CGSize(width: 28, height: 28)
        addSubview(slider)
    }
    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        if slider.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            slider.frame = bounds
            CATransaction.commit()
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    private func normalized(_ value: CGFloat) -> CGFloat {
        let range = CGFloat(source?.maximumValue ?? 1) - CGFloat(source?.minimumValue ?? 0)
        return range > 0 ? min(max((value - CGFloat(source?.minimumValue ?? 0)) / range, 0), 1) : 0
    }

    @objc(attachTo:) func attach(to source: UISlider) {
        self.source = source
        hostedTint = nil
        slider.externalSynchronize(normalized(CGFloat(source.value)))
        synchronize()
    }

    @objc func synchronize() {
        guard let source = source else { return }
        let tint = (source.minimumTrackTintColor ?? UIColor.systemBlue).resolvedColor(with: source.traitCollection)
        if hostedTint?.cgColor != tint.cgColor {
            hostedTint = tint
            slider.trackColor = tint
        }
        slider.backColor = UIColor.label.withAlphaComponent(0.16).resolvedColor(with: source.traitCollection)
        slider.externalEnabled = source.enabled && source.userInteractionEnabled
        if !tracking {
            slider.externalSynchronize(normalized(CGFloat(source.value)))
        }
    }

    /// Called only by hooks attached to the real UISlider's Control methods.
    @objc(setNativeTracking:cancelled:) func setNativeTracking(_ active: Bool, cancelled: Bool) {
        if active {
            if !tracking {
                tracking = true
                slider.externalEnabled = true
                let width = slider.knobSize.width
                let center = width * 0.5 + max(0, slider.bounds.width - width) * normalized(CGFloat(source?.value ?? 0))
                slider.externalSynchronize(normalized(CGFloat(source?.value ?? 0)))
                slider.externalBegin(atFingerX: center)
            }
        } else if tracking {
            tracking = false
            if cancelled { slider.externalCancel() } else { slider.externalEnd() }
            synchronize()
        }
    }

    @objc func updateTrackingValue() {
        guard tracking, let source = source else { return }
        slider.externalHostValue(normalized(CGFloat(source.value)))
    }

}
