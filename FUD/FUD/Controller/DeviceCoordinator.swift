import Foundation

/// Owns the full lifecycle of "who is allowed to run this device's
/// capture/encode pipeline, and is its virtual display supposed to be on
/// right now" - one instance per device (deviceUUID), created lazily by
/// `ServerController`. This is a real finite state machine: `State` is the
/// only place that decides behaviour, every transition happens inside
/// `process(_:)`, and nothing outside this actor ever mutates `state`
/// directly.
///
/// Two properties make it strict rather than "an enum plus some vibes":
///
/// 1. **Events are an ordered queue, not scattered `Task {}` calls.**
///    Calling into an actor's async methods from independent, un-awaited
///    `Task { await ... }` blocks does NOT guarantee they reach the actor in
///    the order they were created - Swift's scheduler is free to interleave
///    them. `submit(_:)` sidesteps that entirely: it's a plain `nonisolated`
///    function that synchronously enqueues onto an `AsyncStream`, called
///    directly (no `await`, no `Task`) from whatever MainActor code
///    triggered the event. A single loop drains that stream one event at a
///    time, so submission order *is* processing order, by construction -
///    not because the scheduler usually behaves.
///
/// 2. **State reflects confirmed outcomes, not optimistic intent.** Starting
///    a pipeline is asynchronous (an HTTP round trip to BetterDisplay) and
///    can fail. The old design set `state = .owned(x)` before that call even
///    ran, so a failure left the device permanently "owned" by a link that
///    was in fact streaming nothing - nothing could ever claim it again
///    without an app restart. Here `start` reports success/failure and
///    `state` only becomes `.owned` if it actually worked; otherwise the
///    device goes back to `.idle` and is claimable again.
actor DeviceCoordinator {
  enum State: Sendable {
    case idle
    case owned(UUID)
    case startingPipeline(UUID)
    case stoppingPipeline(UUID, next: UUID?)
    case gracePeriod(Task<Void, Never>)
  }

  enum Event: Sendable {
    /// `link` wants to own the device's pipeline. `start` actually stands up
    /// the virtual display + capture and reports whether it worked.
    case claim(link: UUID, start: @MainActor @Sendable () async -> Bool)

    /// `link` is gone. If `survivor` is given, ownership (if `link` had it)
    /// hands off to it once `link`'s pipeline has actually stopped. If
    /// `isLastLink` is true (no other link remains for this device at all),
    /// the virtual display goes off now (`deliberate`) or after
    /// `graceSeconds` of nobody reconnecting.
    case depart(
      link: UUID, survivor: UUID?, isLastLink: Bool, deliberate: Bool, graceSeconds: Double,
      stopPipeline: @MainActor @Sendable () async -> Void,
      startPipeline: @MainActor @Sendable () async -> Bool,
      turnDisplayOff: @MainActor @Sendable () async -> Void)

    /// A link for this device showed up again - if a grace period is
    /// running, stop it; the display stays exactly as it is.
    case cancelGrace

    /// Internal: the grace-period timer fired. Carries its own guard against
    /// having been superseded in the meantime (see `process`).
    case graceExpired(turnOff: @MainActor @Sendable () async -> Void)
  }

  private(set) var state: State = .idle
  private nonisolated let continuation: AsyncStream<Event>.Continuation

  /// The link currently running the pipeline, if any - used to route an
  /// on-demand keyframe request. A plain read, so no ordering concerns.
  var currentOwnerLink: UUID? {
    if case .owned(let link) = state { return link }
    return nil
  }

  init() {
    // A handful of events per device (claim/depart/grace) - unbounded would
    // work fine too, but pinning a small buffer makes the "this queue never
    // grows unbounded" intent explicit instead of relying on the default.
    let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(16))
    self.continuation = continuation
    Task { [weak self] in
      for await event in stream {
        guard let self else { return }
        await self.process(event)
      }
    }
  }

  /// Enqueues `event`. Synchronous, `nonisolated`, safe to call from any
  /// context including plain non-async MainActor code - see the type doc
  /// for why this (and not `Task { await ... }`) is what makes ordering
  /// deterministic.
  nonisolated func submit(_ event: Event) {
    continuation.yield(event)
  }

  private func process(_ event: Event) async {
    switch event {
    case .claim(let link, let start):
      await handleClaim(link, start: start)
    case .depart(
      let link, let survivor, let isLastLink, let deliberate, let graceSeconds,
      let stopPipeline, let startPipeline, let turnDisplayOff):
      await handleDepart(
        link, survivor: survivor, isLastLink: isLastLink, deliberate: deliberate,
        graceSeconds: graceSeconds, stopPipeline: stopPipeline, startPipeline: startPipeline,
        turnDisplayOff: turnDisplayOff)
    case .cancelGrace:
      if case .gracePeriod(let task) = state {
        task.cancel()
        state = .idle
      }
    case .graceExpired(let turnOff):
      // The task that produced this event could have been cancelled (and a
      // fresh claim/grace started) between firing and this event actually
      // being processed - only act if we're still in that exact period.
      guard case .gracePeriod = state else { return }
      state = .idle
      await turnOff()
    }
  }

  private func handleClaim(_ link: UUID, start: @MainActor @Sendable () async -> Bool) async {
    switch state {
    case .owned, .startingPipeline, .stoppingPipeline:
      // Already owned (by this link or another) or mid-transition: first
      // claim wins, this one is dropped. Matches the old
      // "claimPipelineOwnership synchronously at HELLO time" guarantee, just
      // enforced by the queue instead of by MainActor timing.
      return
    case .idle, .gracePeriod:
      if case .gracePeriod(let task) = state { task.cancel() }
      state = .startingPipeline(link)
      let ok = await start()
      state = ok ? .owned(link) : .idle
    }
  }

  private func handleDepart(
    _ link: UUID, survivor: UUID?, isLastLink: Bool, deliberate: Bool, graceSeconds: Double,
    stopPipeline: @MainActor @Sendable () async -> Void,
    startPipeline: @MainActor @Sendable () async -> Bool,
    turnDisplayOff: @escaping @MainActor @Sendable () async -> Void
  ) async {
    let wasOwner: Bool = {
      if case .owned(let owner) = state, owner == link { return true }
      return false
    }()
    if wasOwner { state = .stoppingPipeline(link, next: survivor) }
    // Safe to call even when `link` never owned anything - stopping a
    // session with no pipeline is a no-op on the session side.
    await stopPipeline()
    if wasOwner {
      if let survivor {
        state = .startingPipeline(survivor)
        let ok = await startPipeline()
        state = ok ? .owned(survivor) : .idle
      } else {
        state = .idle
      }
    }

    guard isLastLink else { return }
    if deliberate {
      if case .gracePeriod(let task) = state { task.cancel() }
      state = .idle
      await turnDisplayOff()
    } else {
      let task = Task(name: "DeviceCoordinator.grace") { [weak self] in
        try? await Task.sleep(for: .seconds(graceSeconds))
        guard !Task.isCancelled else { return }
        self?.submit(.graceExpired(turnOff: turnDisplayOff))
      }
      state = .gracePeriod(task)
    }
  }
}
