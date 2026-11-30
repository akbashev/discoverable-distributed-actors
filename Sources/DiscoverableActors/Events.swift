public import Distributed
import Synchronization

public import struct Foundation.UUID

#if ClusterSystem
    import DistributedCluster
#endif

/// Identifies one subscription. Spelled out for code `@Discoverable` generates, which can't
/// rely on its module importing Foundation.
public typealias _SubscriberID = UUID

/// What a subscriber's pull for the next event finds. Plumbing between
/// ``DiscoverableActor/subscribe(to:)`` and `@Discoverable`'s generated members.
public enum _EventDelivery: Codable, Sendable {
    /// The next event's data.
    case event(JSONValue)
    /// The subscription is over, and why.
    case ended(SubscriptionEnd)
}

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
/// Subscribers pull: each pull returns an event announced since the last one, or waits for
/// the next, for as long as that takes. Events announced while a subscriber is between pulls
/// wait in its backlog. Whoever observes the actor's properties subscribes to
/// ``PropertiesChanged``, which it always offers.
public final class _DiscoveryEventHub: Sendable {
    /// Events kept for a subscriber that falls behind; older ones are dropped.
    public static let backlogLimit = 1024

    private struct Subscriber {
        let event: String
        var backlog: [JSONValue] = []
        var waiter: CheckedContinuation<_EventDelivery, Never>?
        /// Why it ended while it wasn't waiting: its next pull is told, and it's gone after.
        var ended: SubscriptionEnd?
    }

    /// What it offers, who's subscribed, and why it ended, once the actor ended it.
    private let state: Mutex<(offered: Set<String>, subscribers: [UUID: Subscriber], ended: SubscriptionEnd?)>

    public init(events: Set<String>) {
        self.state = Mutex((events.union([PropertiesChanged.name]), [:], nil))
    }

    /// Whether no one is subscribed.
    public var isEmpty: Bool {
        state.withLock { $0.subscribers.isEmpty }
    }

    /// `subscriber` subscribed to `event`, from now on. Subscribed already, as when it comes back
    /// after it was gone, it starts again: what waited for it before ends, as replaced.
    public func subscribe(_ subscriber: UUID, to event: String) throws {
        let replaced: CheckedContinuation<_EventDelivery, Never>?? = state.withLock { state in
            guard state.offered.contains(event) else { return .none }
            let before = state.subscribers[subscriber]?.waiter
            // To an actor that ended, its first pull says so, and it's gone after.
            state.subscribers[subscriber] = Subscriber(event: event, ended: state.ended)
            return .some(before)
        }
        guard let replaced else { throw DiscoveryError.unknownEvent(event) }
        replaced?.resume(returning: .ended(.replaced))
    }

    /// The subscriber's next event: from its backlog, or the next one announced, whenever that is.
    /// A pull that comes while another waits ends that one, as replaced.
    public func next(for subscriber: UUID) async -> _EventDelivery {
        await withCheckedContinuation { (continuation: CheckedContinuation<_EventDelivery, Never>) in
            let ready: _EventDelivery? = state.withLock { state in
                guard var entry = state.subscribers[subscriber] else { return .ended(state.ended ?? .notSubscribed) }
                if !entry.backlog.isEmpty {
                    let data = entry.backlog.removeFirst()
                    state.subscribers[subscriber] = entry
                    return .event(data)
                }
                if let ended = entry.ended {
                    state.subscribers[subscriber] = nil
                    return .ended(ended)
                }
                entry.waiter?.resume(returning: .ended(.replaced))
                entry.waiter = continuation
                state.subscribers[subscriber] = entry
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    public func unsubscribe(_ subscriber: UUID) {
        let waiter = state.withLock { $0.subscribers.removeValue(forKey: subscriber)?.waiter }
        waiter?.resume(returning: .ended(.unsubscribed))
    }

    /// The events the actor announces from now on, as its code says once it changed, or as it
    /// lives again after it ended. Whoever subscribed to one it no longer announces is ended, as
    /// not offered; everyone else goes on.
    public func offer(_ events: Set<String>) {
        let ended = state.withLock { state in
            // Offering events, it's living again, as an actor made again is.
            state.ended = nil
            state.offered = events.union([PropertiesChanged.name])
            var waiting: [CheckedContinuation<_EventDelivery, Never>] = []
            for (id, var entry) in state.subscribers where !state.offered.contains(entry.event) {
                // One waiting is told now; one between pulls, on its next, after what it has.
                if let waiter = entry.waiter {
                    waiting.append(waiter)
                    state.subscribers[id] = nil
                } else {
                    entry.ended = .notOffered
                    state.subscribers[id] = entry
                }
            }
            return waiting
        }
        for waiter in ended { waiter.resume(returning: .ended(.notOffered)) }
    }

    /// Ends every subscription, as `reason` says: an actor that's removed ends them as ended.
    /// Every pull after is told so too, whoever makes it.
    public func end(_ reason: SubscriptionEnd = .actorEnded) {
        let ended = state.withLock { state in
            let waiters = state.subscribers.values.compactMap(\.waiter)
            state.subscribers = [:]
            state.ended = reason
            return waiters
        }
        for waiter in ended { waiter.resume(returning: .ended(reason)) }
    }

    /// Tells whoever observes the actor's properties that they changed.
    public func propertiesChanged() {
        announce(PropertiesChanged(), named: PropertiesChanged.name)
    }

    /// Hands `event` to every subscriber of `name`: a waiting pull returns it, and a
    /// subscriber between pulls finds it in its backlog.
    public func announce<Event: Encodable>(_ event: Event, named name: String) {
        guard let data = try? JSONValue(encoding: event) else { return }
        let waiters = state.withLock { state in
            var waiters: [CheckedContinuation<_EventDelivery, Never>] = []
            for (id, var entry) in state.subscribers where entry.event == name && entry.ended == nil {
                if let waiter = entry.waiter {
                    waiters.append(waiter)
                    entry.waiter = nil
                } else {
                    entry.backlog.append(data)
                    if entry.backlog.count > Self.backlogLimit { entry.backlog.removeFirst() }
                }
                state.subscribers[id] = entry
            }
            return waiters
        }
        for waiter in waiters {
            waiter.resume(returning: .event(data))
        }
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
    /// On a cluster, each wait for the next event lasts at most `wait`, five minutes unless
    /// given: when nothing comes by then, the subscription fails with the timeout, as it does when
    /// the actor is gone, and the loop throws it. Whoever runs the loop decides what's next.
    public nonisolated func subscribe<Event: Decodable & Sendable>(
        to type: Event.Type, as id: UUID = UUID(), waitingAtMost wait: Duration = .seconds(5 * 60)
    ) async throws -> Announcements<Event> where ActorSystem.ActorID: Codable {
        let system = actorSystem
        return try await subscribe(
            toEventNamed: String(describing: Event.self), as: id, waitingAtMost: wait,
            decode: { data in try data.decode(Event.self, actorSystem: system) })
    }

    /// Observes this actor's properties: each time it says they changed, as
    /// ``subscribe(to:as:waitingAtMost:)`` does otherwise. What they hold isn't given: read them
    /// first, then observe, and read again on each change.
    public nonisolated func observeProperties(
        as id: UUID = UUID(), waitingAtMost wait: Duration = .seconds(5 * 60)
    ) async throws -> Announcements<PropertiesChanged> {
        try await subscribe(
            toEventNamed: PropertiesChanged.name, as: id, waitingAtMost: wait, decode: { _ in PropertiesChanged() })
    }

    /// Subscribes to the event named `name`, each given as its data: for an actor whose events
    /// are known only by name, as ``ObjectDescription/events`` lists them. As
    /// ``subscribe(to:waitingAtMost:)`` does otherwise.
    public nonisolated func subscribe(
        toEventNamed name: String, as id: UUID = UUID(), waitingAtMost wait: Duration = .seconds(5 * 60)
    ) async throws -> Announcements<JSONValue> {
        try await subscribe(toEventNamed: name, as: id, waitingAtMost: wait, decode: { $0 })
    }

    private nonisolated func subscribe<Event: Sendable>(
        toEventNamed name: String, as subscriber: UUID, waitingAtMost wait: Duration,
        decode: @escaping @Sendable (JSONValue) throws -> Event
    ) async throws -> Announcements<Event> {
        try await self._subscribe(subscriber, to: name)
        return Announcements(
            id: subscriber,
            subscription: _EventSubscription(
                next: { try await waiting(atMost: wait) { try await self._nextEvent(for: subscriber) } },
                unsubscribe: { try? await self._unsubscribe(subscriber) }
            ),
            decode: decode
        )
    }
}

/// `pull`, a call that waits for the next event, let wait `atMost`: on a cluster, in place of its
/// usual remote call timeout. Past it, the call fails, as it does when the actor is gone.
private func waiting<Result: Sendable>(
    atMost wait: Duration, _ pull: @Sendable () async throws -> Result
) async throws -> Result {
    #if ClusterSystem
        try await RemoteCall.with(timeout: wait, remoteCall: pull)
    #else
        try await pull()
    #endif
}

/// One subscriber's side of a subscription: pulls its events, and unsubscribes once.
final class _EventSubscription: Sendable {
    private let pull: @Sendable () async throws -> _EventDelivery
    private let unsubscribing: @Sendable () async -> Void
    /// Why it ended: none while it goes on, or when it ended by failing.
    private let ending = Mutex<(isEnded: Bool, why: SubscriptionEnd?)>((false, nil))

    /// Why it ended, once it did and the actor said: none while it goes on.
    var end: SubscriptionEnd? { ending.withLock { $0.why } }

    init(
        next: @escaping @Sendable () async throws -> _EventDelivery,
        unsubscribe: @escaping @Sendable () async -> Void
    ) {
        self.pull = next
        self.unsubscribing = unsubscribe
    }

    /// The next event's data, or `nil` once the subscription has ended. Throws, ending it, when the
    /// actor is gone or the wait runs out.
    func next() async throws -> JSONValue? {
        guard !ending.withLock({ $0.isEnded }) else { return nil }
        if Task.isCancelled {
            await end()
            return nil
        }
        let delivery: _EventDelivery
        do {
            delivery = try await withTaskCancellationHandler {
                try await pull()
            } onCancel: {
                Task { await self.end() }
            }
        } catch {
            // The actor is gone, or the wait ran out: the subscription is over, and says why.
            await end()
            throw error
        }
        switch delivery {
        case .event(let data): return data
        case .ended(let why):
            ending.withLock { $0 = (true, why) }
            return nil
        }
    }

    func end() async {
        let wasEnded = ending.withLock { ending in
            defer { ending.isEnded = true }
            return ending.isEnded
        }
        if !wasEnded { await unsubscribing() }
    }

    deinit {
        guard !ending.withLock({ $0.isEnded }) else { return }
        let unsubscribing = self.unsubscribing
        Task { await unsubscribing() }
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
