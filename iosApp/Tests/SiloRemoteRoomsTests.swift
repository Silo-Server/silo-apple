@testable import Silo
import XCTest

/// The rooms picker's wanted set against a server that settles changes in any
/// order and refuses a second change to a busy room.
final class SiloRemoteRoomsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)
    private let all: Set<String> = ["phone", "den", "bed", "attic"]

    /// `rooms` with `playing` on, as the first snapshot shows it.
    private func picker(playing: Set<String> = ["phone"]) -> SiloRemoteRooms {
        var rooms = SiloRemoteRooms()
        rooms.update(playing: playing, reachable: all)
        return rooms
    }

    /// Sends what is due, and describes it as "add bed" by operation.
    @discardableResult
    private func send(_ rooms: inout SiloRemoteRooms) -> [String: String] {
        let sent = rooms.next()
        for (id, _) in sent { rooms.taken(id) }
        return sent.reduce(into: [:]) {
            $0[$1.change.action.rawValue + " " + $1.change.rooms.sorted().joined(separator: ",")] = $1.id
        }
    }

    private func finish(_ id: String?, _ rooms: inout SiloRemoteRooms, playing: Set<String>, cancelled: Bool = false) throws {
        rooms.update(playing: playing, reachable: all)
        rooms.finished(try XCTUnwrap(id), problem: .didNotStart) { _ in cancelled }
    }

    func testRoomsTurnedOnInQuickSuccessionJoinWithoutWaitingForEachOther() throws {
        var rooms = picker()
        rooms.toggle("den", at: start)
        let den = send(&rooms)
        rooms.toggle("bed", at: start)
        let bed = send(&rooms)
        XCTAssertEqual(Array(den.keys) + Array(bed.keys), ["add den", "add bed"])
        XCTAssertEqual(rooms.wanted, ["phone", "den", "bed"])
        XCTAssertEqual(rooms.joining, ["den", "bed"])
        XCTAssertTrue(send(&rooms).isEmpty, "nothing is sent twice")

        try finish(bed["add bed"], &rooms, playing: ["phone", "bed"])
        XCTAssertEqual(rooms.joining, ["den"])
        try finish(den["add den"], &rooms, playing: ["phone", "bed", "den"])
        XCTAssertTrue(rooms.isSettled)
        XCTAssertTrue(send(&rooms).isEmpty)
    }

    func testOnAndOffBeforeAnythingIsSentAsksForNothing() {
        var rooms = picker()
        for _ in 0..<4 { rooms.toggle("den", at: start) }
        XCTAssertEqual(rooms.wanted, ["phone"])
        XCTAssertTrue(send(&rooms).isEmpty)
    }

    func testTurningARoomOffAgainWhileItJoinsTakesItBack() throws {
        var rooms = picker()
        rooms.toggle("den", at: start)
        let add = send(&rooms)["add den"]
        rooms.toggle("den", at: start)
        XCTAssertEqual(rooms.wanted, ["phone"], "the check empties at once")
        let remove = send(&rooms)["remove den"]
        // On once more. The room is still busy with being taken back.
        rooms.toggle("den", at: start)
        XCTAssertEqual(rooms.joining, ["den"])
        XCTAssertTrue(send(&rooms).isEmpty)
        try finish(add, &rooms, playing: ["phone"], cancelled: true)
        XCTAssertEqual(rooms.joining, ["den"], "the earlier add ending is not this one failing")
        try finish(remove, &rooms, playing: ["phone"])
        XCTAssertTrue(rooms.problems.isEmpty)
        XCTAssertEqual(Array(send(&rooms).keys), ["add den"])
    }

    func testARoomThatStartedBeforeItWasTakenBackIsRemoved() throws {
        var rooms = picker()
        rooms.toggle("den", at: start)
        let add = send(&rooms)["add den"]
        rooms.toggle("den", at: start)
        try finish(add, &rooms, playing: ["phone", "den"])
        XCTAssertEqual(rooms.wanted, ["phone"])
        XCTAssertEqual(Array(send(&rooms).keys), ["remove den"])
    }

    func testOneRoomFailingEmptiesOnlyItsOwnCheck() throws {
        var rooms = picker()
        rooms.set(["phone", "den", "bed"], at: start)
        let adds = send(&rooms)
        rooms.toggle("attic", at: start)
        send(&rooms)
        // It declines at once, while the others still load.
        try finish(adds["add bed"], &rooms, playing: ["phone"])
        XCTAssertEqual(rooms.wanted, ["phone", "den", "attic"])
        XCTAssertEqual(rooms.joining, ["den", "attic"])
        XCTAssertEqual(rooms.problems, ["bed": .didNotStart])
        rooms.toggle("bed", at: start)
        XCTAssertTrue(rooms.problems.isEmpty, "trying again clears it")
        XCTAssertEqual(Array(send(&rooms).keys), ["add bed"])
    }

    func testARoomIsTakenBackOnlyOnceTheServerKnowsOfIt() throws {
        var rooms = picker()
        rooms.toggle("den", at: start)
        let add = try XCTUnwrap(rooms.next().first)
        rooms.toggle("den", at: start)
        XCTAssertTrue(rooms.next().isEmpty, "a remove that gets there first is refused, and the room plays")
        rooms.taken(add.id)
        XCTAssertEqual(Array(send(&rooms).keys), ["remove den"])
    }

    func testARoomThatCannotBeTakenBackStopsOnceItPlays() throws {
        var rooms = picker()
        rooms.toggle("den", at: start)
        let add = send(&rooms)["add den"]
        rooms.toggle("den", at: start)
        rooms.refused(try XCTUnwrap(send(&rooms)["remove den"]), conflict: false, at: start)
        XCTAssertTrue(send(&rooms).isEmpty, "the same answer again and again")
        XCTAssertEqual(rooms.wanted, ["phone"])
        try finish(add, &rooms, playing: ["phone", "den"])
        XCTAssertEqual(Array(send(&rooms).keys), ["remove den"])
    }

    func testARoomThatLeavesWhileItJoinsIsNotAskedForAnything() {
        var rooms = picker()
        rooms.toggle("den", at: start)
        send(&rooms)
        rooms.toggle("den", at: start)
        rooms.update(playing: ["phone"], reachable: ["phone", "bed"])
        XCTAssertTrue(send(&rooms).isEmpty)
    }

    func testARoomThatWouldNotTurnOffSaysWhyWhileItPlaysOn() throws {
        var rooms = picker(playing: ["phone", "den"])
        rooms.toggle("den", at: start)
        let remove = try XCTUnwrap(send(&rooms)["remove den"])
        rooms.finished(remove, problem: .failed)
        rooms.update(playing: ["phone", "den"], reachable: all)
        XCTAssertEqual(rooms.wanted, ["phone", "den"])
        XCTAssertEqual(rooms.problems, ["den": .failed])
        // It stopped and started again since.
        rooms.update(playing: ["phone"], reachable: all)
        rooms.update(playing: ["phone", "den"], reachable: all)
        XCTAssertTrue(rooms.problems.isEmpty)
    }

    func testARequestCutOffByAnotherAppIsSentAgain() {
        var rooms = picker(playing: ["phone", "den"])
        rooms.toggle("den", at: start)
        XCTAssertEqual(rooms.next().map(\.change.action), [.remove])
        rooms.resume(at: start + 100)
        XCTAssertEqual(rooms.next().map(\.change.action), [.remove])
    }

    func testABusyRoomIsAskedForAgainUntilPatienceRunsOut() throws {
        var rooms = picker()
        rooms.toggle("den", at: start)
        rooms.refused(try XCTUnwrap(send(&rooms)["add den"]), conflict: true, at: start + 1)
        XCTAssertEqual(rooms.joining, ["den"], "a conflict is not shown")
        XCTAssertTrue(rooms.problems.isEmpty)
        let second = try XCTUnwrap(send(&rooms)["add den"])
        rooms.refused(second, conflict: true, at: start + SiloRemoteRooms.patience + 1)
        XCTAssertEqual(rooms.problems, ["den": .failed])
        XCTAssertEqual(rooms.wanted, ["phone"])

        rooms.toggle("bed", at: start)
        rooms.refused(try XCTUnwrap(send(&rooms)["add bed"]), conflict: false, at: start)
        XCTAssertEqual(rooms.problems["bed"], .failed, "any other refusal is final")
    }

    func testPlayingOnlyInAnotherRoomMovesASingleStream() throws {
        var rooms = picker()
        rooms.set(["den"], at: start)
        let move = send(&rooms)["move den"]
        XCTAssertTrue(rooms.isMoving)
        // Nothing plays between one screen closing and the next opening.
        rooms.update(playing: [], reachable: all)
        XCTAssertEqual(rooms.wanted, ["den"])
        // The viewer adds a room meanwhile. A move goes alone.
        rooms.toggle("bed", at: start)
        XCTAssertTrue(send(&rooms).isEmpty)
        try finish(move, &rooms, playing: ["den"])
        XCTAssertEqual(Array(send(&rooms).keys), ["add bed"])
    }

    func testAFailedMoveGivesTheCheckBackToTheRoomThatPlaysOn() throws {
        var rooms = picker()
        rooms.set(["den"], at: start)
        try finish(send(&rooms)["move den"], &rooms, playing: ["phone"])
        XCTAssertEqual(rooms.wanted, ["phone"])
        XCTAssertEqual(rooms.problems, ["den": .didNotStart])
        XCTAssertTrue(send(&rooms).isEmpty)
    }

    /// The room to move to is switched off before it gets there.
    func testARoomThatVanishesWhileItTakesOverLeavesTheOldOnePlaying() throws {
        var rooms = picker()
        rooms.set(["den"], at: start)
        let move = send(&rooms)["move den"]
        rooms.update(playing: ["phone"], reachable: ["phone", "bed"])
        rooms.finished(try XCTUnwrap(move), problem: .didNotStart)
        XCTAssertEqual(rooms.wanted, ["phone"])
        XCTAssertTrue(rooms.isSettled)
    }

    /// One room is busy with something else. The other stops at once.
    func testRoomsTurnOffWithoutWaitingForEachOther() throws {
        var rooms = picker(playing: ["phone", "den", "bed"])
        rooms.set(["phone"], at: start)
        let sent = send(&rooms)
        XCTAssertEqual(sent.keys.sorted(), ["remove bed", "remove den"])
        rooms.refused(try XCTUnwrap(sent["remove bed"]), conflict: true, at: start)
        try finish(sent["remove den"], &rooms, playing: ["phone", "bed"])
        XCTAssertEqual(Array(send(&rooms).keys), ["remove bed"], "only that one is asked again")
    }

    /// The server refuses to stop the last playing room while others only join.
    func testRoomsThatGiveWayPlayOnUntilTheNewOneDoes() throws {
        var rooms = picker(playing: ["phone", "den"])
        rooms.set(["bed", "attic"], at: start)
        let add = send(&rooms)
        XCTAssertEqual(add.keys.sorted(), ["add attic", "add bed"])
        rooms.update(playing: ["phone", "den", "bed"], reachable: all)
        XCTAssertEqual(send(&rooms).keys.sorted(), ["remove den", "remove phone"])

        // Neither makes it: the rooms from before stay on.
        rooms = picker(playing: ["phone", "den"])
        rooms.set(["bed"], at: start)
        try finish(send(&rooms)["add bed"], &rooms, playing: ["phone", "den"])
        XCTAssertEqual(rooms.wanted, ["phone", "den"])
        XCTAssertTrue(send(&rooms).isEmpty)
    }

    /// Tapping the new room and then the old one switches between them, also
    /// on an account with a single stream.
    func testSwitchingRoomsWithoutASpareStreamHandsItOver() throws {
        func finish(_ id: String?, _ rooms: inout SiloRemoteRooms, playing: Set<String>, _ problem: SiloRemoteRooms.Problem) throws {
            rooms.update(playing: playing, reachable: all)
            rooms.finished(try XCTUnwrap(id), problem: problem)
        }
        // The old room went off while the new one was still asking.
        var rooms = picker()
        rooms.toggle("den", at: start)
        let add = send(&rooms)["add den"]
        rooms.toggle("phone", at: start)
        XCTAssertEqual(rooms.wanted, ["den"], "the old check is off at once")
        XCTAssertTrue(send(&rooms).isEmpty, "it plays on until the new room does")
        try finish(add, &rooms, playing: ["phone"], .noStreams)
        XCTAssertEqual(rooms.joining, ["den"])
        XCTAssertTrue(rooms.problems.isEmpty)
        let move = send(&rooms)
        XCTAssertEqual(Array(move.keys), ["move den"])
        try finish(move["move den"], &rooms, playing: ["den"], .didNotStart)
        XCTAssertTrue(rooms.isSettled)

        // It went off after the answer.
        rooms = picker()
        rooms.toggle("den", at: start)
        try finish(send(&rooms)["add den"], &rooms, playing: ["phone"], .noStreams)
        XCTAssertEqual(rooms.problems, ["den": .noStreams])
        XCTAssertEqual(rooms.wanted, ["phone"], "nothing stops unless the viewer turns it off")
        XCTAssertTrue(send(&rooms).isEmpty)
        XCTAssertTrue(rooms.toggle("phone", at: start))
        XCTAssertEqual(Array(send(&rooms).keys), ["move den"])

        // Two rooms give way: one frees its stream, the other plays on.
        rooms = picker(playing: ["phone", "bed"])
        rooms.set(["den"], at: start)
        try finish(send(&rooms)["add den"], &rooms, playing: ["phone", "bed"], .noStreams)
        let remove = send(&rooms)
        XCTAssertEqual(Array(remove.keys), ["remove phone"])
        try finish(remove["remove phone"], &rooms, playing: ["bed"], .failed)
        let handover = send(&rooms)
        XCTAssertEqual(Array(handover.keys), ["move den"])
        try finish(handover["move den"], &rooms, playing: ["bed"], .noStreams)
        XCTAssertEqual(rooms.problems, ["den": .noStreams], "asked for once more, not forever")
        XCTAssertEqual(rooms.wanted, ["bed"])
    }

    func testTheLastRoomStaysOn() {
        var rooms = picker()
        XCTAssertFalse(rooms.toggle("phone", at: start))
        rooms.toggle("den", at: start)
        XCTAssertTrue(rooms.toggle("phone", at: start), "another room is wanted now")
        XCTAssertFalse(rooms.toggle("den", at: start))
        XCTAssertEqual(rooms.wanted, ["den"])
    }

    func testEveryTVGoesBackToTheRoomsFromBefore() throws {
        let tvs: Set<String> = ["den", "bed", "attic"]
        var rooms = picker(playing: ["phone", "den"])
        rooms.setAll(tvs, leader: "den", at: start)
        XCTAssertEqual(rooms.wanted, all)
        let adds = send(&rooms)
        XCTAssertEqual(adds.keys.sorted(), ["add attic", "add bed"])
        rooms.setAll(tvs, leader: "den", at: start)
        XCTAssertEqual(rooms.wanted, ["phone", "den"])
        XCTAssertEqual(send(&rooms).keys.sorted(), ["remove attic", "remove bed"])

        rooms = picker(playing: tvs)
        rooms.setAll(tvs, leader: "bed", at: start)
        XCTAssertEqual(rooms.wanted, ["bed"], "something has to play on")
    }

    func testChangesMadeElsewhereShowWithoutBeingUndone() {
        var rooms = picker(playing: ["phone", "den"])
        rooms.update(playing: ["phone", "bed"], reachable: all)
        XCTAssertEqual(rooms.wanted, ["phone", "bed"])
        XCTAssertTrue(send(&rooms).isEmpty)
        rooms.toggle("den", at: start)
        rooms.update(playing: ["phone", "bed"], reachable: ["phone", "bed"])
        XCTAssertEqual(rooms.wanted, ["phone", "bed"], "a room that went away is no longer waited for")
    }
}
