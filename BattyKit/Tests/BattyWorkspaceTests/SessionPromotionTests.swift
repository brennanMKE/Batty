// SessionPromotionTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct SessionPromotionTests {
    private let ids = (0..<10).map { _ in UUID() }
    private let base = Date(timeIntervalSince1970: 1_000_000)

    private func at(_ seconds: Double) -> Date { base.addingTimeInterval(seconds) }

    @Test func returnsNilWhenTheSessionIsAlreadyInTheTopFive() {
        let order = Array(ids[0..<8])
        #expect(SessionPromotion.reorder(order, promoting: order[4], lastWorked: [:]) == nil)
        #expect(SessionPromotion.reorder(order, promoting: order[0], lastWorked: [:]) == nil)
    }

    @Test func returnsNilWithFiveOrFewerSessions() {
        let order = Array(ids[0..<5])
        #expect(SessionPromotion.reorder(order, promoting: order[4], lastWorked: [:]) == nil)
        #expect(SessionPromotion.reorder(order, promoting: UUID(), lastWorked: [:]) == nil)
    }

    @Test func returnsNilForAnUnknownSession() {
        #expect(SessionPromotion.reorder(Array(ids[0..<8]), promoting: UUID(), lastWorked: [:]) == nil)
    }

    @Test func promotedSessionTakesTheLeastRecentlyWorkedSlot() throws {
        let order = Array(ids[0..<8])
        let worked: [UUID: Date] = [order[0]: at(50), order[1]: at(40), order[2]: at(10), order[3]: at(30), order[4]: at(20)]
        let result = try #require(SessionPromotion.reorder(order, promoting: order[6], lastWorked: worked))
        #expect(result == [order[0], order[1], order[6], order[3], order[4], order[2], order[5], order[7]])
    }

    @Test func unworkedTopSessionsAreDisplacedBeforeWorkedOnes() throws {
        let order = Array(ids[0..<7])
        let worked: [UUID: Date] = [order[0]: at(1), order[2]: at(2), order[3]: at(3), order[4]: at(4)]
        let result = try #require(SessionPromotion.reorder(order, promoting: order[6], lastWorked: worked))
        #expect(result == [order[0], order[6], order[2], order[3], order[4], order[1], order[5]])
    }

    @Test func tiesDisplaceTheSessionNearestPositionFive() throws {
        let order = Array(ids[0..<7])
        let result = try #require(SessionPromotion.reorder(order, promoting: order[5], lastWorked: [:]))
        #expect(result == [order[0], order[1], order[2], order[3], order[5], order[4], order[6]])
    }

    @Test func otherSessionsKeepTheirRelativeOrder() throws {
        let worked: [UUID: Date] = [ids[0]: at(1), ids[1]: at(5), ids[2]: at(5), ids[3]: at(5), ids[4]: at(5)]
        let result = try #require(SessionPromotion.reorder(ids, promoting: ids[8], lastWorked: worked))
        #expect(result == [ids[8], ids[1], ids[2], ids[3], ids[4], ids[0], ids[5], ids[6], ids[7], ids[9]])
    }

    @Test func theSeparatorGoesUnderTheFifthSessionOnlyAboveFive() {
        let indexes = [0, 1, 5, 6, 12].map { SessionPromotion.separatorIndex(sessionCount: $0, isOn: true) }
        #expect(indexes == [nil, nil, nil, 4, 4])
    }

    @Test func noSeparatorWithTheSettingOff() {
        for count in [0, 1, 5, 6, 12] {
            #expect(SessionPromotion.separatorIndex(sessionCount: count, isOn: false) == nil, "\(count) Sessions")
        }
    }
}
