import AppKit
import SwiftUI
import XCTest
@testable import SpaceHelperApp

final class IntervalPickerTests: XCTestCase {
    func testSavedRangesSurviveTheRemovalOfTheMonitorStartRange() throws {
        let decoder = JSONDecoder()
        for interval in ChangeInterval.allCases {
            XCTAssertEqual(try decoder.decode([ChangeInterval].self, from: JSONEncoder().encode([interval])), [interval])
        }
        var view = LocationViewPreferences(changeInterval: .minute, sortField: .change, ascending: true,
                                           directoryPath: "/r/a", fuzzySearch: true, searchScope: .directory,
                                           stoppedAt: Date(timeIntervalSince1970: 7))
        let current = try JSONEncoder().encode(view)
        XCTAssertEqual(try decoder.decode(LocationViewPreferences.self, from: current), view)
        XCTAssertFalse(view.changesByPath)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: current) as? [String: Any])
        XCTAssertNotNil(saved.removeValue(forKey: "changesByPath"))
        XCTAssertEqual(try decoder.decode(LocationViewPreferences.self, from: JSONSerialization.data(withJSONObject: saved)), view)
        view.changeInterval = .day
        for removed in ["会话", "2小时"] {
            let old = String(decoding: current, as: UTF8.self).replacingOccurrences(of: "1分钟", with: removed)
            XCTAssertEqual(try decoder.decode(LocationViewPreferences.self, from: Data(old.utf8)), view)
        }
    }

    func testStopsAreOrderedAndRoundTripThroughTheSlider() {
        let seconds = ChangeInterval.allCases.map(\.seconds)
        XCTAssertEqual(seconds, seconds.sorted())
        for (index, interval) in ChangeInterval.allCases.enumerated() {
            XCTAssertEqual(IntervalSlider.position(of: interval), Double(index))
            XCTAssertEqual(IntervalSlider.stop(at: Double(index) + 0.4), interval)
        }
        XCTAssertEqual(IntervalSlider.stop(at: -3), .minute)
        XCTAssertEqual(IntervalSlider.stop(at: 99), .week)
    }

    @MainActor func testSliderAppliesTheRangeOnceWhenTheDragEnds() throws {
        final class Choice: ObservableObject { @Published var interval = ChangeInterval.fifteenMinutes; var writes = [ChangeInterval]() }
        struct Host: View {
            @ObservedObject var choice: Choice
            var body: some View {
                IntervalPickerContent(interval: Binding { choice.interval } set: { choice.interval = $0; choice.writes.append($0) })
            }
        }
        let choice = Choice()
        let host = NSHostingView(rootView: Host(choice: choice))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date() + 0.3)
        let track = try XCTUnwrap(host.subviews.max { $0.frame.width < $1.frame.width })
        func send(_ type: NSEvent.EventType, _ stop: Int) throws {
            let local = NSPoint(x: 10 + 5 + 28.2 * CGFloat(stop), y: track.frame.midY)
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: host.convert(local, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            RunLoop.main.run(until: Date() + 0.05)
        }
        try send(.leftMouseDown, 2)
        for stop in 3...7 { try send(.leftMouseDragged, stop) }
        XCTAssertEqual(choice.writes, [], "A range was queried while dragging")
        try send(.leftMouseUp, 7)
        XCTAssertEqual(choice.interval, .twelveHours)
        XCTAssertEqual(choice.writes, [.twelveHours])
        // Press the track away from the knob.
        try send(.leftMouseDown, 1)
        try send(.leftMouseUp, 1)
        XCTAssertEqual(choice.writes, [.twelveHours, .fiveMinutes])
        // A range chosen elsewhere moves the knob without another query.
        choice.interval = .week
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(choice.writes, [.twelveHours, .fiveMinutes])
        try send(.leftMouseDown, 10)
        try send(.leftMouseDragged, 9)
        try send(.leftMouseUp, 9)
        XCTAssertEqual(choice.writes, [.twelveHours, .fiveMinutes, .threeDays])
    }
}
