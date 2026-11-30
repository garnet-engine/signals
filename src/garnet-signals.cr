require "set"
require "weak_ref"

# Base class for every error raised by Garnet shards.
#
# Each shard raises its own `Error` subclass (for example
# `Garnet::Physics::Error`), so `rescue Garnet::Error` catches any engine
# failure. `ArgumentError` stays reserved for invalid arguments. Shards that
# do not depend on one another each reopen this class with this same
# declaration, so whichever loads first defines it.
class Garnet::Error < Exception
end

module Garnet::Signals
  # Base class for errors raised by `garnet-signals`.
  class Error < Garnet::Error
  end

  # Returns an identity key for *object* that doesn't keep it alive: its
  # address with every bit inverted (like bdwgc's `HIDE_POINTER`). A raw
  # `object_id` is the address, which Boehm's conservative scan treats as a
  # pointer wherever it is stored (snapshots, caches keyed by
  # `Snapshot#source_id`, pending sets). Same idea as
  # `Garnet::Graphics.cache_key`.
  def self.identity(object : Reference) : UInt64
    ~object.object_id
  end

  # Raised when a computed value reads itself while it is being evaluated.
  class CycleError < Error
  end

  struct Snapshot(T)
    getter value : T
    # Identity of the signal that produced the snapshot (`Signals.identity`).
    getter source_id : UInt64
    getter revision : UInt64

    def initialize(@value, @source_id, @revision)
    end
  end

  class Subscription
    getter? active = true
    getter priority : Int32

    def initialize(@priority = 0, &@callback : ->)
    end

    def invalidate : Nil
      @callback.call if @active
    end

    # Stops delivering invalidations. Repeated calls have no effect.
    def close : Nil
      @active = false
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      !@active
    end

    # Older name for `#close`.
    @[Deprecated("Use `#close`")]
    def dispose : Nil
      close
    end
  end

  # Type-erased base for dependency edges. Public callers use Readable(T).
  abstract class ReadableBase
    abstract def __subscribe(priority : Int32 = 0, &block : ->) : Subscription
  end

  abstract class Readable(T) < ReadableBase
    @subscribers = [] of WeakRef(Subscription)

    abstract def get : T
    abstract def revision : UInt64

    def snapshot : Snapshot(T)
      value = get
      Snapshot.new(value, Signals.identity(self), revision)
    end

    protected def changed : Nil
      active = [] of Subscription
      @subscribers.reject! do |reference|
        if subscription = reference.value
          active << subscription
          false
        else
          true
        end
      end
      Runtime.batch { active.each { |subscription| Runtime.enqueue(subscription) } }
    end

    def __subscribe(priority : Int32 = 0, &block : ->) : Subscription
      Subscription.new(priority, &block).tap { |subscription| @subscribers << WeakRef.new(subscription) }
    end
  end

  module Runtime
    extend self

    @@collectors = [] of Proc(ReadableBase, Nil)
    @@pending = [] of Subscription
    @@pending_ids = Set(UInt64).new
    @@batch_depth = 0
    @@flushing = false

    def record(source : ReadableBase) : Nil
      @@collectors.last?.try(&.call(source))
    end

    def collect(collector : Proc(ReadableBase, Nil), &)
      @@collectors << collector
      begin
        yield
      ensure
        @@collectors.pop
      end
    end

    def enqueue(subscription : Subscription) : Nil
      id = Signals.identity(subscription)
      unless @@pending_ids.includes?(id)
        @@pending_ids << id
        @@pending << subscription
      end
      flush if @@batch_depth == 0 && !@@flushing
    end

    def batch(&) : Nil
      @@batch_depth += 1
      begin
        yield
      ensure
        @@batch_depth -= 1
        flush if @@batch_depth == 0
      end
    end

    private def flush : Nil
      return if @@flushing
      @@flushing = true
      begin
        until @@pending.empty?
          index = @@pending.each_index.min_by { |pending_index| @@pending[pending_index].priority }
          subscription = @@pending.delete_at(index)
          @@pending_ids.delete(Signals.identity(subscription))
          subscription.invalidate
        end
      ensure
        @@flushing = false
      end
    end
  end

  # Mutable shared identity containing a copied or immutable value.
  class Constant(T) < Readable(T)
    def initialize(@value : T)
    end

    def get : T
      Runtime.record(self)
      @value
    end

    def revision : UInt64
      0_u64
    end
  end

  # Mutable shared identity containing a copied or immutable value.
  class State(T) < Readable(T)
    @revision = 0_u64

    def initialize(@value : T)
    end

    def get : T
      Runtime.record(self)
      @value
    end

    def set(value : T) : Bool
      return false if value == @value
      @value = value
      @revision &+= 1
      changed
      true
    end

    def update(&block : T -> T) : Bool
      set(yield @value)
    end

    def revision : UInt64
      @revision
    end
  end

  # Lazily evaluated value whose dependencies are discovered while evaluating.
  class Computed(T) < Readable(T)
    @dependencies = Hash(ReadableBase, Subscription).new
    @value : T
    @initialized = false
    @dirty = true
    @evaluating = false
    @revision = 0_u64

    def initialize(&@calculate : -> T)
      @value = uninitialized T
    end

    def get : T
      raise CycleError.new("A computed signal depends on itself") if @evaluating
      recompute if @dirty
      Runtime.record(self)
      @value
    end

    def revision : UInt64
      get
      @revision
    end

    private def invalidate : Nil
      return if @dirty
      @dirty = true
      changed
    end

    private def recompute : Nil
      next_dependencies = Set(ReadableBase).new
      @evaluating = true
      begin
        next_value = Runtime.collect(->(source : ReadableBase) { next_dependencies << source }) do
          @calculate.call
        end
      ensure
        @evaluating = false
      end

      @dependencies.reject! do |source, subscription|
        unless next_dependencies.includes?(source)
          subscription.close
          true
        end
      end
      next_dependencies.each do |source|
        @dependencies[source] ||= source.__subscribe { invalidate }
      end

      changed_value = @initialized && next_value != @value
      @value = next_value
      @revision &+= 1 if changed_value
      @initialized = true
      @dirty = false
    end
  end

  class Watch(T)
    @closed = false
    @value : T
    @subscription : Subscription

    def initialize(@source : Readable(T), &@callback : T, T ->)
      @value = @source.get
      @subscription = @source.__subscribe(priority: 1) { invalidate }
    end

    def invalidate : Nil
      return if @closed
      value = @source.get
      return if value == @value
      previous = @value
      @value = value
      @callback.call(value, previous)
    end

    # Stops observing the source. Repeated calls have no effect.
    def close : Nil
      return if @closed
      @closed = true
      @subscription.close
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed
    end

    # Older name for `#close`.
    @[Deprecated("Use `#close`")]
    def dispose : Nil
      close
    end

    # Older name for `#closed?`.
    @[Deprecated("Use `#closed?`")]
    def disposed? : Bool
      closed?
    end
  end

  # Observes changes to *source*, yielding the new value followed by the previous value.
  #
  # Registration reads the initial value. The callback runs on a later change
  # when the observed value compares unequal. Keep the watch and close it
  # when the observer is no longer needed.
  def self.watch(source : Readable(T), &block : T, T ->) : Watch(T) forall T
    Watch.new(source, &block)
  end

  # Defers subscription delivery until the outermost batch exits.
  def self.batch(&) : Nil
    Runtime.batch { yield }
  end
end
