import XCTest
@testable import Story

// Pure tests: which actions the Story Home CTA row shows for each Story state.
final class StoryHomeCTATests: XCTestCase {
    private let film = UUID()

    private func plan(active: Bool = true, moments: Int = 5, plannable: Bool = true,
                      latest: StoryHomeCTA.LatestFilm? = nil) -> StoryHomeCTA.Plan {
        StoryHomeCTA.plan(isActive: active, momentCount: moments, isPlannable: plannable, latest: latest)
    }

    func testEmptyStoryShootsOrAddsFromLibrary() {
        let p = plan(moments: 0, plannable: false)
        XCTAssertEqual(p.primary, .shoot)
        XCTAssertEqual(p.secondary, .addFromLibrary)
        XCTAssertFalse(p.showsAddLink)          // already the secondary; not shown twice
    }

    func testNothingAnalyzedYetKeepsShootPrimaryAndCreateDisabled() {
        let p = plan(moments: 3, plannable: false)
        XCTAssertEqual(p.primary, .shoot)
        XCTAssertEqual(p.secondary, .create(enabled: false))
        XCTAssertTrue(p.showsAddLink)
    }

    func testPlannableMakesCreatePrimary() {
        // The screenshot case: 38 Moments ready to cut, no film yet.
        let p = plan(moments: 38, plannable: true)
        XCTAssertEqual(p.primary, .create(enabled: true))
        XCTAssertEqual(p.secondary, .shoot)
        XCTAssertNil(p.previousOutputId)
    }

    func testCurrentFilmIsWatched() {
        let p = plan(latest: .init(outputId: film, isCurrent: true))
        XCTAssertEqual(p.primary, .viewFilm(outputId: film))
        XCTAssertEqual(p.secondary, .shoot)
        XCTAssertNil(p.previousOutputId)
    }

    func testOutdatedFilmOffersUpdateAndPrevious() {
        let p = plan(latest: .init(outputId: film, isCurrent: false))
        XCTAssertEqual(p.primary, .updateFilm(enabled: true))
        XCTAssertEqual(p.secondary, .shoot)
        XCTAssertEqual(p.previousOutputId, film)
    }

    func testOutdatedFilmUpdateDisabledWhenNothingPlannable() {
        XCTAssertEqual(plan(plannable: false, latest: .init(outputId: film, isCurrent: false)).primary,
                       .updateFilm(enabled: false))
    }

    func testCompletedStoryHasNoShootAndNoAddLink() {
        let watched = plan(active: false, latest: .init(outputId: film, isCurrent: true))
        XCTAssertEqual(watched.primary, .viewFilm(outputId: film))
        XCTAssertNil(watched.secondary)
        XCTAssertFalse(watched.showsAddLink)

        let ready = plan(active: false, plannable: true)
        XCTAssertEqual(ready.primary, .create(enabled: true))
        XCTAssertNil(ready.secondary)

        let blocked = plan(active: false, moments: 0, plannable: false)
        XCTAssertEqual(blocked.primary, .create(enabled: false))
        XCTAssertNil(blocked.secondary)
    }

    func testNewMomentCountCountsOnlyMomentsAddedAfterTheFilm() {
        let made = Date(timeIntervalSince1970: 1_800_000_000)
        let dates = [made.addingTimeInterval(-60), made.addingTimeInterval(60), made.addingTimeInterval(120)]
        XCTAssertEqual(StoryHomeCTA.newMomentCount(filmCreatedAt: made, momentAddedDates: dates), 2)
        XCTAssertEqual(StoryHomeCTA.newMomentCount(filmCreatedAt: made, momentAddedDates: []), 0)
    }
}
