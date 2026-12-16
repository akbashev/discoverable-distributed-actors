import DiscoverableActors
import Distributed
import DistributedCluster
import Foundation
import Testing

/// A bell whose events change as it runs, as an actor whose code changes does: it keeps one hub
/// for its whole life, and says which events it offers.
distributed actor ChangingBell: DiscoverableActor {
    typealias ActorSystem = ClusterSystem

    private let events = _DiscoveryEventHub<ClusterSystem>(events: ["Rang"])

    distributed func describe() -> ObjectDescription {
        ObjectDescription(type: "ChangingBell", description: nil, actions: [:])
    }

    @discardableResult
    distributed func invoke(_ action: String, arguments: JSONValue, through type: String?) throws -> JSONValue {
        nil
    }

    distributed func read(property name: String) throws -> JSONValue { nil }

    distributed func _subscribe(_ subscriber: UUID, to event: String, sendingTo receiver: ActorReference, demand: Int)
        throws
    {
        try events.subscribe(subscriber, to: event, sendingTo: receiver, demand: demand, using: actorSystem)
    }

    distributed func _request(_ demand: Int, for subscriber: UUID) throws {
        try events.request(demand, for: subscriber)
    }

    distributed func _unsubscribe(_ subscriber: UUID) {
        events.unsubscribe(subscriber)
    }

    distributed func ring(by visitor: String) {
        events.announce(Rang(by: visitor), named: "Rang")
    }

    distributed func open() {
        events.announce(Opened(), named: "Opened")
    }

    distributed func offer(_ names: Set<String>) {
        events.offer(names)
    }

    distributed func end() {
        events.end()
    }

    distributed func changed() {
        events.propertiesChanged()
    }
}

@Suite(.serialized)
struct ChangingEventsTests {
    /// What a subscription heard until it ended, and why it ended.
    private func heard<Event: Sendable>(_ events: Announcements<Event>) async throws -> ([Event], SubscriptionEnd?) {
        var heard: [Event] = []
        for try await event in events { heard.append(event) }
        return (heard, events.end)
    }

    @Test(.timeLimit(.minutes(1)))
    func offeringOtherEventsKeepsTheirSubscribersAndEndsTheRest() async throws {
        try await withTwoNodes { first, second in
            let bell = ChangingBell(actorSystem: first)
            let remote = try ChangingBell.resolve(id: bell.id, using: second)
            let rings = try await remote.subscribe(to: Rang.self)
            await #expect(throws: DiscoveryError.unknownEvent("Opened")) {
                _ = try await remote.subscribe(to: Opened.self)
            }

            try await bell.offer(["Rang", "Opened"])
            let openings = try await remote.subscribe(to: Opened.self)
            try await bell.ring(by: "Ada")
            try await bell.open()
            var ringing = rings.makeAsyncIterator()
            #expect(try await ringing.next() == Rang(by: "Ada"))
            var opening = openings.makeAsyncIterator()
            #expect(try await opening.next() == Opened())

            // Rang is no longer offered: its subscription ends, as not offered; Opened's goes on.
            try await bell.offer(["Opened"])
            #expect(try await ringing.next() == nil)
            #expect(rings.end == .notOffered)
            try await bell.open()
            #expect(try await opening.next() == Opened())
            await openings.cancel()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anActorThatEndsEndsEverySubscription() async throws {
        try await withTwoNodes { first, second in
            let bell = ChangingBell(actorSystem: first)
            let remote = try ChangingBell.resolve(id: bell.id, using: second)
            let rings = try await remote.subscribe(to: Rang.self)
            let observed = try await remote.observeProperties()
            try await bell.end()

            #expect(try await heard(rings).1 == .actorEnded)
            #expect(try await heard(observed).1 == .actorEnded)
            // Subscribing after it ended is told so at once; offering events again, it lives.
            let late = try await remote.subscribe(to: Rang.self)
            #expect(try await heard(late).1 == .actorEnded)
            try await bell.offer(["Rang"])
            let again = try await remote.subscribe(to: Rang.self)
            try await bell.ring(by: "Ada")
            var ringing = again.makeAsyncIterator()
            #expect(try await ringing.next() == Rang(by: "Ada"))
            await again.cancel()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func subscribingAgainByTheSameIdReplacesWhatWasLeft() async throws {
        try await withTwoNodes { first, second in
            let bell = ChangingBell(actorSystem: first)
            let remote = try ChangingBell.resolve(id: bell.id, using: second)
            let id = UUID()
            let before = try await remote.subscribe(to: Rang.self, as: id)
            let waiting = Task { try await heard(before) }
            // Its pull is waiting by now.
            try await Task.sleep(for: .milliseconds(300))

            let again = try await remote.subscribe(to: Rang.self, as: id)
            let (left, why) = try await waiting.value
            #expect(left.isEmpty)
            #expect(why == .replaced)
            try await bell.ring(by: "Ada")
            var ringing = again.makeAsyncIterator()
            #expect(try await ringing.next() == Rang(by: "Ada"))
            await again.cancel()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func observersHearThatPropertiesChanged() async throws {
        try await withTwoNodes { first, second in
            let bell = ChangingBell(actorSystem: first)
            let remote = try ChangingBell.resolve(id: bell.id, using: second)
            let observed = try await remote.observeProperties()
            try await bell.changed()
            var changes = observed.makeAsyncIterator()
            #expect(try await changes.next() == PropertiesChanged())
            // New events offered don't end observing.
            try await bell.offer([])
            try await bell.changed()
            #expect(try await changes.next() == PropertiesChanged())
            await observed.cancel()
            try await bell.changed()
            #expect(try await changes.next() == nil)
        }
    }
}
