import Foundation

func polishRenderFixtureTests() {
    let directory = URL(fileURLWithPath: "Tests/fixtures/polish", isDirectory: true)
    let source = PolishRenderFixtures.source()
    for fixture in PolishRenderFixtures.cases() {
        let url = directory.appendingPathComponent(fixture.name + ".png")
        guard let reference = PolishRenderer.load(url),
              let actual = PolishRenderer.render(fixture.doc, source: source),
              let comparison = PolishRenderFixtures.compare(actual, reference, fixture: fixture) else {
            check(false, "could not compare the Mac reference for \(fixture.name)")
            continue
        }
        check(comparison.geometryMatches, "\(fixture.name) Mac geometry channel difference \(comparison.geometryPeak)")
        for (index, label) in comparison.labels.enumerated() {
            check(label.matches, "\(fixture.name) Mac label \(index) mean \(label.mean), unmatched coverage \(label.outlierFraction)")
        }
    }
}
