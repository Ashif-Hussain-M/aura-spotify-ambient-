import AppKit
import Foundation

@MainActor
final class OverlayClockView: NSView {
    private let dateLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private var minuteTimer: Timer?
    private var isTicking: Bool = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupLabels()
        refreshClockText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        minuteTimer?.invalidate()
    }

    private func setupLabels() {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowBlurRadius = 10
        shadow.shadowOffset = NSSize(width: 0, height: -2)

        dateLabel.alignment = .center
        dateLabel.textColor = NSColor.white.withAlphaComponent(0.70)
        dateLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        dateLabel.isBezeled = false
        dateLabel.drawsBackground = false
        dateLabel.isEditable = false
        dateLabel.isSelectable = false
        dateLabel.shadow = shadow

        timeLabel.alignment = .center
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.90)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 44, weight: .thin)
        timeLabel.isBezeled = false
        timeLabel.drawsBackground = false
        timeLabel.isEditable = false
        timeLabel.isSelectable = false
        timeLabel.shadow = shadow

        addSubview(dateLabel)
        addSubview(timeLabel)
    }

    override func layout() {
        super.layout()
        let timeSize = max(32, round(bounds.height * 0.04))
        let dateSize = max(11, round(timeSize * 0.28))

        dateLabel.font = NSFont.systemFont(ofSize: dateSize, weight: .medium)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: timeSize, weight: .thin)

        dateLabel.sizeToFit()
        timeLabel.sizeToFit()

        let topPadding = max(36, round(bounds.height * 0.055))
        let dateY = bounds.height - topPadding - dateLabel.frame.height
        let timeY = dateY - timeLabel.frame.height - 2

        dateLabel.frame = NSRect(
            x: round((bounds.width - dateLabel.frame.width) * 0.5),
            y: dateY,
            width: dateLabel.frame.width,
            height: dateLabel.frame.height
        )
        timeLabel.frame = NSRect(
            x: round((bounds.width - timeLabel.frame.width) * 0.5),
            y: timeY,
            width: timeLabel.frame.width,
            height: timeLabel.frame.height
        )
    }

    func setActive(_ active: Bool) {
        if active {
            refreshClockText()
            if !isTicking {
                isTicking = true
                scheduleNextMinuteTick()
            }
        } else {
            isTicking = false
            minuteTimer?.invalidate()
            minuteTimer = nil
        }
    }

    private func refreshClockText() {
        let now = Date()
        dateLabel.stringValue = Self.dateFormatter.string(from: now)
        timeLabel.stringValue = Self.timeFormatter.string(from: now)
        needsLayout = true
    }

    private func scheduleNextMinuteTick() {
        minuteTimer?.invalidate()
        guard isTicking else { return }

        let now = Date()
        let secondsIntoMinute = Calendar.current.component(.second, from: now)
        let delay = max(1.0, TimeInterval(60 - secondsIntoMinute) + 0.05)

        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isTicking else { return }
                self.refreshClockText()
                self.scheduleNextMinuteTick()
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        minuteTimer = timer
    }
}
