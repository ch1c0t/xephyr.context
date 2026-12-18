require "spec"
require "./fixtures/xephyr_context"
require "./fixtures/readiness_frame"

describe "XephyrContext::TextRecognition" do
  it "recognizes a new framebuffer in the background and reuses its cached result" do
    fixture = XephyrContextFixture.new
    recognition = XephyrContext::TextRecognition.new(fixture.context)

    begin
      frame = ReadinessFrame.new
      timestamp = Time.utc.to_unix_ms
      fixture.publish_frame(timestamp, frame.pixels, frame.width, frame.height)

      result = recognition.wait_for_current_state(10.seconds)
      result.timestamp.should eq(timestamp)
      result.text.upcase.should contain("READY")
      result.success?.should be_true

      recognition.latest_for_current_state.not_nil!.same?(result).should be_true
      recognition.wait_for_current_state.same?(result).should be_true
    ensure
      recognition.close
      fixture.close
    end
  end

  it "shares the background recognizer with wait_until" do
    fixture = XephyrContextFixture.new
    recognition = XephyrContext::TextRecognition.new(fixture.context)

    begin
      frame = ReadinessFrame.new
      timestamp = Time.utc.to_unix_ms

      state = recognition.wait_until("ready", 10.seconds) do
        fixture.publish_frame(timestamp, frame.pixels, frame.width, frame.height)
      end

      state.timestamp.should eq(timestamp)
      result = recognition.latest_for_current_state
      result.should_not be_nil
      result = result.not_nil!
      result.timestamp.should eq(timestamp)
      result.text.downcase.should contain("ready")
    ensure
      recognition.close
      fixture.close
    end
  end

  it "continues waiting when a custom text matcher rejects an intermediate frame" do
    fixture = XephyrContextFixture.new
    recognition = XephyrContext::TextRecognition.new(fixture.context)

    begin
      frame = ReadinessFrame.new
      first_timestamp = Time.utc.to_unix_ms + 1_000
      second_timestamp = first_timestamp + 1
      matcher_calls = 0
      matcher = ->(text : String) {
        matcher_calls += 1
        text.downcase.includes?("ready") && matcher_calls >= 2
      }

      spawn do
        sleep 100.milliseconds
        fixture.publish_frame(first_timestamp, frame.pixels, frame.width, frame.height)
        sleep 750.milliseconds
        fixture.publish_frame(second_timestamp, frame.pixels, frame.width, frame.height)
      end

      state = recognition.wait_until("second readiness frame", 10.seconds,
        XephyrContext::ScreenRegion.full_screen, matcher)

      state.timestamp.should eq(second_timestamp)
      matcher_calls.should be >= 2
    ensure
      recognition.close
      fixture.close
    end
  end

  it "unregisters its mutation callback and stops its worker on close" do
    fixture = XephyrContextFixture.new
    recognition = XephyrContext::TextRecognition.new(fixture.context)

    begin
      fixture.context.@mutation_callbacks.size.should eq(1)
      recognition.close
      fixture.context.@mutation_callbacks.should be_empty

      expect_raises(Exception, "Text recognition is closed") do
        recognition.wait_for_current_state
      end
    ensure
      recognition.close
      fixture.close
    end
  end
end
