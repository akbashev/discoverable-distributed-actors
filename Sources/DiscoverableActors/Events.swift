public import Distributed
public import DistributedActorSequence
import Synchronization

public import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
public import struct Foundation.UUID

/// Identifies one subscription. Spelled out for code `@Discoverable` generates, which can't
/// rely on its module importing Foundation.
public typealias _SubscriberID = UUID

/// Why a subscription ended.
public enum SubscriptionEnd: String, Codable, Sendable, Equatable {
    /// Its subscriber unsubscribed.
    case unsubscribed
    /// It was subscribed again under the same id, as when its subscriber came back: the new
    /// subscription goes on in its place.
    case replaced
    /// The actor no longer announces the event, as when its code changed.
    case notOffered
    /// The actor ended, as when it was removed: nothing more comes from it.
    case actorEnded
    /// There's no such subscription.
    case notSubscribed
}

/// That an actor's properties changed, as whoever observes them hears it: what they read now is
/// what's new. The Thing Description's `observeallproperties`.
public struct PropertiesChanged: Codable, Sendable, Equatable {
    /// The name observing subscribes to, which no event of an actor's own can have.
    public static let name = "$properties"

    public init() {}
}

/// The subscriptions to an actor's events. `@Discoverable(events:)` keeps one per actor, for its
/// whole life; an actor whose events change as it runs keeps one too, and says which it offers.
///
/// It sends each event to its subscribers as it's announced, never more than each has requested,
/// as a distributed sequence's continuation does: no call waits for an event. Events announced
/// while a subscriber requests no more wait for it, the oldest dropped past
/// ``backlogLimit``. Whoever observes the actor's properties subscribes to
/// ``PropertiesChanged``, which it always offers.
public final class _DiscoveryEventHub<ActorSystem: DistributedActorSystem<any Codable>>: Sendable
where ActorSystem.ActorID: Codable {
    /// Events kept for a subscriber that falls behind; older ones are dropped.
    public static var backlogLimit: Int { 1024 }

    private let subscribers = SequenceSubscribers<UUID, ActorSystem>(buffering: .bufferingNewest(backlogLimit))
    /// What it offers, the event each subscriber subscribed to, and why it ended, once the actor
    /// ended it.
    private let state: Mutex<(offered: Set<String>, events: [UUID: String], ended: SubscriptionEnd?)>
    private let encoder = JSONEncoder()

    public init(events: Set<String>) {
        self.state = Mutex((events.union([PropertiesChanged.name]), [:], nil))
    }

    /// Whether no one is subscribed.
    public var isEmpty: Bool {
        subscribers.isEmpty
    }

    /// `subscriber` subscribed to `event`, from now on, its events sent to `receiver`, on `system`,
    /// `demand` of them to start with. Subscribed already, as when it comes back after it was gone,
    /// it starts again: what it subscribed with before ends, as replaced. To an actor that ended,
    /// its subscription ends at once, saying so.
    public func subscribe(
        _ subscriber: UUID, to event: String, sendingTo receiver: ActorReference, demand: Int,
        using system: ActorSystem
    ) throws {
        let delivering = try SequenceSubscriber<ActorSystem>.resolve(id: receiver.actorID(using: system), using: system)
        let ended: SubscriptionEnd?? = state.withLock { state in
            guard state.offered.contains(event) else { return .none }
            if state.ended == nil { state.events[subscriber] = event }
            return .some(state.ended)
        }
        guard let ended else { throw DiscoveryError.unknownEvent(event) }
        subscribers.subscribe(subscriber, subscriber: delivering, demand: demand, replaced: Self.completion(.replaced))
        if let ended { subscribers.finish(subscriber, with: Self.completion(ended)) }
    }

    /// `subscriber` requests `demand` more of its events.
    public func request(_ demand: Int, for subscriber: UUID) throws {
        try subscribers.request(demand, for: subscriber)
    }

    public func unsubscribe(_ subscriber: UUID) {
        _ = state.withLock { $0.events.removeValue(forKey: subscriber) }
        subscribers.cancel(subscriber)
    }

    /// The events the actor announces from now on, as its code says once it changed, or as it
    /// lives again after it ended. Whoever subscribed to one it no longer announces is ended, as
    /// not offered; everyone else goes on.
    public func offer(_ events: Set<String>) {
        let dropped = state.withLock { state in
            // Offering events, it's living again, as an actor made again is.
            state.ended = nil
            state.offered = events.union([PropertiesChanged.name])
            let dropped = state.events.filter { !state.offered.contains($0.value) }.map(\.key)
            for subscriber in dropped { state.events[subscriber] = nil }
            return dropped
        }
        for subscriber in dropped { subscribers.finish(subscriber, with: Self.completion(.notOffered)) }
    }

    /// The actor ended, as `reason` says: every subscription ends, saying so, and whoever subscribes
    /// after is told so at once.
    public func end(_ reason: SubscriptionEnd = .actorEnded) {
        state.withLock { state in
            state.events = [:]
            state.ended = reason
        }
        subscribers.finishAll(with: Self.completion(reason))
    }

    /// Tells whoever observes the actor's properties that they changed.
    public func propertiesChanged() {
        announce(PropertiesChanged(), named: PropertiesChanged.name)
    }

    /// Sends `event` to every subscriber of `name`, as each can take it.
    public func announce<Event: Encodable>(_ event: Event, named name: String) {
        guard let data = try? encoder.encode(JSONValue(encoding: event)) else { return }
        let subscribed = state.withLock { state in
            Set(state.events.filter { $0.value == name }.map(\.key))
        }
        guard !subscribed.isEmpty else { return }
        subscribers.yield(bytes: data, to: subscribed)
    }

    /// How a subscription ended, as its subscriber reads it back.
    private static func completion(_ end: SubscriptionEnd) -> SequenceCompletion {
        (try? .finished(for: end)) ?? .finished
    }
}

extension _DiscoverySupport {
    /// An event affordance for `type`: its schema's description, and the schema as its data.
    public static func event<Event: Describable>(_ type: Event.Type) -> ObjectEvent {
        let schema = Event.jsonSchema
        let description: String? = if case .string(let text)? = schema["description"] { text } else { nil }
        return ObjectEvent(description: description, data: schema)
    }
}

extension DiscoverableActor {
    /// Subscribes to the `Event`s this actor announces, to receive them in a loop:
    ///
    /// ```swift
    /// let requests = try await shop.subscribe(to: RefundRequested.self)
    /// for try await request in requests { … }
    /// ```
    ///
    /// It returns once subscribed, so no event announced afterwards is missed, and throws if
    /// subscribing fails, e.g. when the actor doesn't announce `Event`. The subscription ends
    /// on ``Announcements/cancel()``, when the loop's task is cancelled, once the subscription
    /// and every loop over it are gone, or as the actor ends it: ``Announcements/end`` says why.
    ///
    /// `id` is the subscription's: a subscriber that subscribes again by its own id, as when it
    /// comes back after it was gone, replaces what it left behind.
    ///
    public nonisolated func subscribe<Event: Decodable & Sendable>(
        to type: Event.Type, as id: UUID = UUID()
    ) async throws -> Announcements<Event> where ActorSystem.ActorID: Codable {
        let system = actorSystem
        return try await subscribe(
            toEventNamed: String(describing: Event.self), as: id,
            decode: { data in try data.decode(Event.self, actorSystem: system) })
    }

    /// Observes this actor's properties: each time it says they changed, as
    /// ``subscribe(to:as:)`` does otherwise. What they hold isn't given: read them first, then
    /// observe, and read again on each change.
    public nonisolated func observeProperties(
        as id: UUID = UUID()
    ) async throws -> Announcements<PropertiesChanged> where ActorSystem.ActorID: Codable {
        try await subscribe(toEventNamed: PropertiesChanged.name, as: id, decode: { _ in PropertiesChanged() })
    }

    /// Subscribes to the event named `name`, each given as its data: for an actor whose events
    /// are known only by name, as ``ObjectDescription/events`` lists them. As
    /// ``subscribe(to:as:)`` does otherwise.
    public nonisolated func subscribe(
        toEventNamed name: String, as id: UUID = UUID()
    ) async throws -> Announcements<JSONValue> where ActorSystem.ActorID: Codable {
        try await subscribe(toEventNamed: name, as: id, decode: { $0 })
    }

    private nonisolated func subscribe<Event: Sendable>(
        toEventNamed name: String, as subscriber: UUID, decode: @escaping @Sendable (JSONValue) throws -> Event
    ) async throws -> Announcements<Event> where ActorSystem.ActorID: Codable {
        let subscription = try await SequenceSubscription<ActorSystem>.subscribe(
            on: actorSystem,
            subscribe: { receiver, demand in
                try await self._subscribe(subscriber, to: name, sendingTo: try ActorReference(receiver), demand: demand)
            },
            request: { demand, _ in try await self._request(demand, for: subscriber) },
            cancel: { _ in try await self._unsubscribe(subscriber) })
        return Announcements(id: subscriber, subscription: _EventSubscription(subscription), decode: decode)
    }
}

/// One subscriber's side of a subscription: takes its events as they're sent, and ends once.
final class _EventSubscription: Sendable {
    private let next: @Sendable () async throws -> Data?
    private let cancelling: @Sendable () async -> Void
    private let reason: @Sendable () -> SubscriptionEnd?
    private let decoder = JSONDecoder()

    init<System>(_ subscription: SequenceSubscription<System>) {
        self.next = { try await subscription.next() }
        self.cancelling = { await subscription.cancel() }
        self.reason = { subscription.reason(as: SubscriptionEnd.self) }
    }

    /// Why it ended, once it did and the actor said: none while it goes on.
    var end: SubscriptionEnd? { reason() }

    /// The next event's data, or `nil` once the subscription has ended. Throws, ending it, when the
    /// actor is gone.
    func next() async throws -> JSONValue? {
        guard let data = try await next() else { return nil }
        return try decoder.decode(JSONValue.self, from: data)
    }

    func end() async {
        await cancelling()
    }
}

/// The events of one subscription, made by ``DiscoverableActor/subscribe(to:)``, in the order
/// they're announced. Meant for one loop at a time.
public struct Announcements<Event: Sendable>: AsyncSequence, Identifiable, Sendable {
    public typealias Element = Event
    public typealias Failure = any Error

    /// This subscription's identity, unique among all subscriptions.
    public let id: UUID
    private let subscription: _EventSubscription
    private let decode: @Sendable (JSONValue) throws -> Event

    init(id: UUID, subscription: _EventSubscription, decode: @escaping @Sendable (JSONValue) throws -> Event) {
        self.id = id
        self.subscription = subscription
        self.decode = decode
    }

    /// Unsubscribes; a loop over it ends.
    public func cancel() async {
        await subscription.end()
    }

    /// Why it ended, once the actor ended it: unsubscribed, replaced, no longer offered, or the
    /// actor's end. None while it goes on, when it was cancelled here, or when it failed.
    public var end: SubscriptionEnd? { subscription.end }

    public func makeAsyncIterator() -> Iterator {
        Iterator(subscription: subscription, decode: decode)
    }

    public struct Iterator: AsyncIteratorProtocol {
        let subscription: _EventSubscription
        let decode: @Sendable (JSONValue) throws -> Event

        public mutating func next() async throws -> Event? {
            guard let data = try await subscription.next() else { return nil }
            return try decode(data)
        }
    }
}
