import SwiftUI
import XCTest

final class CustomHeatmapTests: XCTestCase {
    func testStatisticsUseEverySampleIncludingExtremesHiddenByCompression() {
        let samples: [CustomItemsModule.CustomHeatmapSample] = [
            .value(-10), .value(4), .failure(), .value(6), .value(50), .value(5)
        ]
        XCTAssertEqual(CustomHeatmapView.slots(from: samples, capacity: 3).map(\.value), [4, 6, 5])
        let stats = CustomHeatmapView.Statistics(samples)
        XCTAssertEqual(stats.range, -10...50)
        XCTAssertEqual(stats.failures, 1)
        let failures = CustomHeatmapView.Statistics([.failure(), .failure()])
        XCTAssertNil(failures.range)
        XCTAssertEqual(failures.failures, 2)
        XCTAssertNil(CustomHeatmapView.Statistics([]).range)
    }

    func testExtremeFiniteValuesKeepAllFiveLevelsWithoutOverflow() {
        XCTAssertEqual(CustomHeatmapView.levelOpacities, [0.22, 0.42, 0.62, 0.82, 1])
        for magnitude in [1e308, Double.leastNormalMagnitude] {
            let levels = [-magnitude, -magnitude / 2, 0, magnitude / 2, magnitude].map {
                CustomHeatmapView.levelIndex(for: $0, minimum: -magnitude, maximum: magnitude)
            }
            XCTAssertEqual(levels, [0, 1, 2, 3, 4])
        }
        XCTAssertEqual(CustomHeatmapView.format(-1e308), "-1e+308")
    }

    @MainActor
    func testSummaryIsLegibleOnBothBackgrounds() throws {
        for dark in [false, true] {
            let chart = CustomHeatmapView(values: [.value(123), .failure()])
                .frame(width: 450)
                .background(dark ? Color.black : Color.white)
                .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: chart)
            renderer.scale = 2
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            // 只取摘要文字区，排除上方样本及右侧图例。检查字心，避开抗锯齿边缘。
            var contrast: CGFloat = 0
            for y in 30..<image.pixelsHigh {
                for x in 0..<(image.pixelsWide / 2) {
                    guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    contrast = max(contrast, dark ? color.greenComponent : 1 - color.greenComponent)
                }
            }
            XCTAssertGreaterThan(contrast, 0.4)
        }
    }
}
