import XCTest
@testable import Backlit

/// Deterministic model of documented fade/ready-gate behavior. This is a
/// software regression fixture, not evidence of the real Mac's capabilities.
final class ClosedLidGateReplayTests: XCTestCase {
    final class Model {
        var now = 0.0
        var appliedNits = 856.0
        var duration = 0.3
        var state = 1
        var startFactor = 0.0
        var startTime = 0.0
        var fadeDuration = 0.3
        var factor: Double {
            let elapsed = max(0,now-startTime)
            let phase = min(1,elapsed/max(0.001,fadeDuration))
            let progress = phase >= 1 ? 1 : 1-(1+6.51*phase)*exp(-6.51*phase)
            return startFactor + ((state == 2 ? 1.0 : 0.0)-startFactor)*progress
        }
        func make() -> ClosedLidEffect {
            .init(interface:.init(sample:{ .init(factor:self.factor,appliedNits:self.appliedNits,multiplier:1) }, duration:{ self.duration=$0;return true }, logicalState:{ next in
                guard next != self.state else { return true }
                let current=self.factor
                self.startFactor=current;self.state=next;self.fadeDuration=self.duration == 0 ? 0.3 : self.duration
                self.startTime=self.now + (next == 2 && current == 0 ? 0.65 : 0.017)
                return true
            }, keepKeyboardDark:{ true }, now:{ self.now }))
        }
    }
    func testDimNetworkMeterSurvivesDelayedFramesWithoutRaisingTheRequest() throws {
        // Successive positive requests from a 2,500 Mbps session. The
        // synthetic delays are deliberately longer than our 50 ms timer.
        let percentages = [0.040855, 0.047979, 0.019885, 0.012116, 0.007039,
                           0.029780, 0.018923, 0.005794, 0.028390]
        for intervals in [[0.05], [0.05, 0.065, 0.1, 0.15, 0.2], [0.1, 0.2],
                          [0.05, 0.05, 0.05, 0.1, 0.05, 0.15]] {
            let model = Model()
            let controller = model.make()
            var fade = NetworkFade()
            var index = 0
            var minimum = Double.infinity
            var totalError = 0.0
            while model.now < Double(percentages.count) {
                let request = percentages[Int(model.now)] / 100
                fade.update(output: request, at: model.now)
                let ceiling = fade.ceiling, interval = fade.planningInterval
                model.appliedNits = ceiling * 1000
                if index == 0 { model.startFactor = request / ceiling }
                let target = request / ceiling
                XCTAssertEqual(target * ceiling, request, accuracy: 1e-12)
                let step = try controller.plan(target, frameInterval: interval, openSourceLevel: ceiling)
                try controller.execute(step)
                model.now += intervals[index % intervals.count]
                let nits = model.factor * model.appliedNits
                minimum = min(minimum, nits)
                totalError += abs(nits - request * 1000)
                index += 1
            }
            // The recorded Mac reported disabled below approximately 0.01
            // in this trace. This is a test threshold, never an output floor.
            XCTAssertGreaterThan(minimum, 0.01, "\(intervals)")
            XCTAssertLessThan(totalError / Double(index), 0.1, "\(intervals)")
            let off = try controller.plan(0, frameInterval: 0.1, openSourceLevel: 0)
            XCTAssertEqual(off.commands.last?.state, 1)
            XCTAssertEqual(off.commands.last?.duration, 0)
        }
    }

    func testAbruptNetworkDropAfterLateFrameStaysLitWithoutDelayingOff() throws {
        let model = Model()
        model.appliedNits = 12.5
        model.startFactor = 0.9 / 1.25
        let controller = model.make()
        var fade = NetworkFade()
        fade.update(output: 0.0001, at: 0)
        fade.update(output: 0.009, at: 0.3)
        for n in 1...10 { fade.update(output: 0.009, at: 0.3 + Double(n) * 0.05) }
        model.now = 0.85
        model.startTime = model.now
        XCTAssertEqual(model.factor * model.appliedNits, 9, accuracy: 1e-10)
        fade.update(output: 0.00006, at: model.now)
        let drop = try controller.plan(0.00006 / fade.ceiling, frameInterval: fade.planningInterval,
                                       openSourceLevel: fade.ceiling)
        try controller.execute(drop)
        model.now += 0.3
        XCTAssertGreaterThan(model.factor * model.appliedNits, 0.01)
        XCTAssertLessThan(model.factor * model.appliedNits, 1)
        let off = try controller.plan(0, frameInterval: fade.planningInterval, openSourceLevel: 0)
        XCTAssertEqual(off.commands.last?.duration, 0)
        XCTAssertEqual(off.commands.last?.state, 1)
    }

    func testChangingBreatheRequestsAllowDelayedFirstRise() throws {
        let model=Model(),controller=model.make()
        var maximum=0.0
        for tick in 0..<80 {
            model.now=Double(tick)*0.05
            let target=0.04 + 0.9*(1-cos(model.now*2))/2
            try controller.apply(target)
            maximum=max(maximum,model.factor)
        }
        XCTAssertGreaterThan(maximum,0.5,"Changing effect requests must not continually rearm the zero-rise gate")
    }
    func testStaticInteriorSettlesWithoutContinuousEndpointHunting() throws {
        let model=Model(),controller=model.make()
        var tail:[Double]=[]
        for tick in 0..<100 {
            model.now=Double(tick)*0.05;try controller.apply(0.3)
            if tick>70 {tail.append(model.factor)}
        }
        XCTAssertTrue(tail.allSatisfy { abs($0-0.3)<0.025 },"Steady interior output should hold after settling")
    }
    func testDelayedLowSteadyStartupDoesNotFlashFullScale() throws {
        let model=Model(),controller=model.make();var peak=0.0
        for tick in 0..<50 {
            model.now=Double(tick)*0.05;try controller.apply(0.3);peak=max(peak,model.factor)
        }
        XCTAssertLessThan(peak,0.4)
    }

}
