require "./spec_helper"

module Garnet::SignalsSpec
  describe Garnet::Signals::State do
    it "publishes only semantic value changes" do
      state = Garnet::Signals::State.new(4)
      state.get.should eq(4)
      state.revision.should eq(0_u64)

      state.set(4).should be_false
      state.revision.should eq(0_u64)

      state.set(7).should be_true
      state.get.should eq(7)
      state.revision.should eq(1_u64)
    end
  end

  describe Garnet::Signals::Constant do
    it "adapts an immutable value to the readable contract" do
      constant = Garnet::Signals::Constant.new(12)
      constant.get.should eq(12)
      constant.revision.should eq(0_u64)
      constant.snapshot.source_id.should eq(Garnet::Signals.identity(constant))
    end
  end

  describe Garnet::Signals::Computed do
    it "tracks dependencies and recomputes lazily" do
      left = Garnet::Signals::State.new(2)
      right = Garnet::Signals::State.new(3)
      evaluations = 0
      sum = Garnet::Signals::Computed.new do
        evaluations += 1
        left.get + right.get
      end

      sum.get.should eq(5)
      sum.get.should eq(5)
      evaluations.should eq(1)

      left.set(8)
      evaluations.should eq(1)
      sum.get.should eq(11)
      evaluations.should eq(2)
      sum.revision.should eq(1_u64)
    end

    it "replaces conditional dependencies" do
      enabled = Garnet::Signals::State.new(true)
      first = Garnet::Signals::State.new(1)
      second = Garnet::Signals::State.new(2)
      evaluations = 0
      selected = Garnet::Signals::Computed.new do
        evaluations += 1
        enabled.get ? first.get : second.get
      end

      selected.get.should eq(1)
      enabled.set(false)
      selected.get.should eq(2)
      evaluations.should eq(2)

      first.set(10)
      selected.get.should eq(2)
      evaluations.should eq(2)
    end

    it "rejects dependency cycles" do
      recursive = nil.as(Garnet::Signals::Computed(Int32)?)
      recursive = Garnet::Signals::Computed.new { recursive.not_nil!.get + 1 }
      expect_raises(Garnet::Signals::CycleError) { recursive.not_nil!.get }
      Garnet::Signals::CycleError.new.should be_a(Garnet::Signals::Error)
      Garnet::Signals::Error.new.should be_a(Garnet::Error)
    end
  end

  describe Garnet::Signals do
    it "coalesces watchers at the end of a batch" do
      left = Garnet::Signals::State.new(1)
      right = Garnet::Signals::State.new(2)
      sum = Garnet::Signals::Computed.new { left.get + right.get }
      changes = [] of Tuple(Int32, Int32)
      watch = Garnet::Signals.watch(sum) { |value, previous| changes << {value, previous} }

      Garnet::Signals.batch do
        left.set(3)
        right.set(4)
      end

      changes.should eq([{7, 3}])
      watch.close
      left.set(8)
      changes.should eq([{7, 3}])
    end

    it "supports computed values composed from computed values" do
      source = Garnet::Signals::State.new(2)
      doubled = Garnet::Signals::Computed.new { source.get * 2 }
      label = Garnet::Signals::Computed.new { "value=#{doubled.get}" }

      label.get.should eq("value=4")
      source.set(6)
      label.get.should eq("value=12")
    end

    it "publishes stable identity and revision snapshots" do
      source = Garnet::Signals::State.new("first")

      first = source.snapshot
      second = source.snapshot
      first.source_id.should eq(second.source_id)
      first.revision.should eq(second.revision)
      first.value.should eq("first")

      source.set("second")
      changed = source.snapshot
      changed.source_id.should eq(first.source_id)
      changed.revision.should be > first.revision
      changed.value.should eq("second")
    end

    it "suppresses computed watcher callbacks when the result is unchanged" do
      source = Garnet::Signals::State.new(2)
      parity = Garnet::Signals::Computed.new { source.get.even? }
      changes = 0
      watch = Garnet::Signals.watch(parity) { |_value, _previous| changes += 1 }

      source.set(4)
      changes.should eq(0)
      source.set(5)
      changes.should eq(1)
      watch.close
    end

    it "propagates a diamond dependency without observable intermediate values" do
      source = Garnet::Signals::State.new(1)
      doubled = Garnet::Signals::Computed.new { source.get * 2 }
      tripled = Garnet::Signals::Computed.new { source.get * 3 }
      total = Garnet::Signals::Computed.new { doubled.get + tripled.get }
      changes = [] of Tuple(Int32, Int32)
      watch = Garnet::Signals.watch(total) { |value, previous| changes << {value, previous} }

      source.set(2)

      changes.should eq([{10, 5}])
      watch.close
    end

    it "closes watches idempotently and keeps dispose as an alias" do
      source = Garnet::Signals::State.new(1)
      changes = [] of Int32
      watch = Garnet::Signals.watch(source) { |value, _previous| changes << value }
      watch.closed?.should be_false
      watch.close
      watch.close
      watch.closed?.should be_true
      source.set(2)
      changes.should be_empty

      legacy = Garnet::Signals.watch(source) { |value, _previous| changes << value }
      legacy.dispose
      legacy.closed?.should be_true
      source.set(3)
      changes.should be_empty
    end
  end
end
