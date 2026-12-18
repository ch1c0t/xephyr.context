require "amqp-client"
require "compress/deflate"
require "base64"
require "json"
require "./lib_tesseract"
require "log"

class XephyrContext
  module StartMutationConsumers
    private def start_mutation_consumers : Nil
      return if @mutation_consumers_started || @stopped
    
      @mutation_consumers_started = true
    
      @spatial_queue.consume("#{@consumer_prefix}-spatial") do |payload|
        next if @stopped
    
        windows = parse_spatial_windows(payload)
        next if windows == @current_spatial_data
    
        @current_spatial_data = windows
    
        if previous_state = @latest_state
          state = State.new(
            windows:    windows,
            raw_pixels: previous_state.raw_pixels,
            width:      previous_state.width,
            height:     previous_state.height,
            timestamp:  previous_state.timestamp
          )
    
          @latest_state = state
          @mutation_callbacks.each(&.call(state))
          Log.trace { "[XephyrContext] Spatial metadata changed windows=#{windows.size} frame=#{state.timestamp}" }
        end
      rescue ex : Exception
        Log.error(exception: ex) { "[XephyrContext Client Error] Failed applying spatial mutation: #{ex.message}" }
      end
    
      @canvas_queue.consume("next", "#{@consumer_prefix}-canvas") do |payload|
        next if @stopped
    
        state = build_state_snapshot(payload)
        @latest_state = state
        @mutation_callbacks.each(&.call(state))
      rescue ex : Exception
        Log.error(exception: ex) { "[XephyrContext Client Error] Failed parsing canvas mutation: #{ex.message}" }
      end
    end
  end

  module EachMutation
    @mutation_callbacks = [] of Proc(State, Nil)
    @mutation_consumers_started = false
    @stopped = false
    
    def each_mutation(&block : State ->)
      raise "XephyrContext is stopped" if @stopped
    
      @mutation_callbacks << block
      start_mutation_consumers
    end
    
    def remove_mutation_callback(callback : Proc(State, Nil)) : Nil
      @mutation_callbacks.delete(callback)
      nil
    end
    
    def stop : Nil
      return if @stopped
    
      @stopped = true
      begin
        @canvas_queue.stop
      ensure
        @spatial_queue.stop
      end
    end
    
    include StartMutationConsumers
  end

  module Private
    private def build_state_snapshot(payload : JSON::Any) : State
      timestamp = payload["timestamp"].as_i64
      raw_pixels = inflate_canvas_bytes(payload["data"].as_s)
    
      State.new(
        windows:    @current_spatial_data, # Blends from the active spatial background cache
        raw_pixels: raw_pixels,
        width:      payload["width"].as_i,
        height:     payload["height"].as_i,
        timestamp:  timestamp
      )
    end
    
    private def parse_spatial_windows(payload : JSON::Any) : Array(JSON::Any)
      payload["windows"]?.try(&.as_a) || [] of JSON::Any
    rescue Exception
      [] of JSON::Any
    end
    
    private def inflate_canvas_bytes(base64_string : String) : Slice(UInt8)
      compressed_bytes = Base64.decode(base64_string)
      decompressed_io = IO::Memory.new
      IO.copy(Compress::Deflate::Reader.new(IO::Memory.new(compressed_bytes)), decompressed_io)
      decompressed_io.to_slice.dup
    end
  end

  class Queue
    getter name : String
    @consumer_tag : String? = nil
    @stopped = false
    
    def initialize(@name : String, @channel : ::AMQP::Client::Channel)
      queue_args = ::AMQP::Client::Arguments.new({"x-max-age" => "2D"})
      @channel.queue_declare(name: @name, args: queue_args, durable: true)
    end
    
    def consume(consumer_tag : String? = nil, &block : JSON::Any ->) : Nil
      Log.debug { "[Queue] consume name=#{@name.inspect}" }
    
      @consumer_tag = consumer_tag
      @stopped = false
      @channel.basic_consume(@name, tag: consumer_tag || "", no_ack: true) do |msg|
        next if @stopped
    
        Log.trace { "[Queue] message received name=#{@name.inspect}" }
    
        begin
          payload = JSON.parse(msg.body_io)
          Log.trace { "[Queue] payload parsed name=#{@name.inspect}" }
    
          block.call payload
          Log.trace { "[Queue] callback completed name=#{@name.inspect}" }
        rescue ex : Exception
          Log.error(exception: ex) { "[Queue] ERROR name=#{@name.inspect}: #{ex.class}: #{ex.message}" }
        end
      end
    
      Log.debug { "[Queue] basic_consume registered name=#{@name.inspect}" }
    end
    
    def stop : Nil
      @stopped = true
      consumer_tag = @consumer_tag
      return unless consumer_tag
    
      @consumer_tag = nil
      @channel.basic_cancel(consumer_tag)
    end
  end

  module Replay
    def replay_mutations(offset : String = "first", &block : State ->) : Nil
      @canvas_queue.consume(offset, "#{@consumer_prefix}-replay") do |payload|
        state = build_state_snapshot(payload)
        block.call(state)
      rescue ex : Exception
        Log.error(exception: ex) { "[XephyrContext Replay Error] Failed parsing canvas mutation: #{ex.message}" }
      end
    end
  end

  class ScreenRegion
    getter x : Float64
    getter y : Float64
    getter width : Float64
    getter height : Float64
    
    def initialize(@x : Float64, @y : Float64, @width : Float64, @height : Float64)
      raise "Region origin must be within 0.0..1.0" unless @x >= 0.0 && @x < 1.0 && @y >= 0.0 && @y < 1.0
      raise "Region dimensions must be positive" unless @width > 0.0 && @height > 0.0
      raise "Region must fit within the screen" unless @x + @width <= 1.0 && @y + @height <= 1.0
    end
    
    def self.full_screen : ScreenRegion
      new(0.0, 0.0, 1.0, 1.0)
    end
    
    def self.top_fourth : ScreenRegion
      new(0.0, 0.0, 1.0, 0.25)
    end
    
    def self.bottom_tenth : ScreenRegion
      new(0.0, 0.9, 1.0, 0.1)
    end
    def self.first_quadrant : ScreenRegion
      new(0.5, 0.0, 0.5, 0.5)
    end
    
    def self.second_quadrant : ScreenRegion
      new(0.0, 0.0, 0.5, 0.5)
    end
    
    def self.third_quadrant : ScreenRegion
      new(0.0, 0.5, 0.5, 0.5)
    end
    
    def self.fourth_quadrant : ScreenRegion
      new(0.5, 0.5, 0.5, 0.5)
    end
    
    
    def self.from_symbol(symbol : Symbol) : ScreenRegion
      case symbol
      when :full_screen  then full_screen
      when :top_fourth   then top_fourth
      when :bottom_tenth then bottom_tenth
      when :first_quadrant  then first_quadrant
      when :second_quadrant then second_quadrant
      when :third_quadrant  then third_quadrant
      when :fourth_quadrant then fourth_quadrant
      else
        raise ArgumentError.new("Unknown screen region: #{symbol.inspect}")
      end
    end
  end

  class State
    getter windows : Array(JSON::Any)
    getter raw_pixels : Slice(UInt8)
    getter timestamp : Int64
    
    getter width : Int32
    getter height : Int32
    
    def initialize(@windows, @raw_pixels, @timestamp, @width, @height)
    end
  end

  class Stream
    getter name : String
    @consumer_tag : String? = nil
    @stopped = false
    
    def initialize(@name : String, @channel : ::AMQP::Client::Channel)
      queue_args = ::AMQP::Client::Arguments.new({
        "x-max-age" => "2D",
        "x-queue-type" => "stream",
      })
    
      Log.debug { "[Stream] declare name=#{@name.inspect}" }
      @channel.queue_declare(name: @name, args: queue_args, durable: true)
      @channel.prefetch(100)
    end
    
    def consume(offset : String? = nil, consumer_tag : String? = nil, &block : JSON::Any ->) : Nil
      Log.debug { "[Stream] consume name=#{@name.inspect} offset=#{offset.inspect}" }
    
      args = consumer_arguments(offset)
      Log.debug { "[Stream] basic_consume name=#{@name.inspect}" }
    
      @consumer_tag = consumer_tag
      @stopped = false
      previous_received_at : Time::Instant? = nil
      @channel.basic_consume(@name, tag: consumer_tag || "", no_ack: false, args: args) do |msg|
        if @stopped
          begin
            @channel.basic_ack(msg.delivery_tag)
          rescue ex : Exception
            Log.error(exception: ex) { "[Stream] ACK after stop failed: #{ex.class}: #{ex.message}" }
          end
          next
        end
    
        received_at = Time.instant
        receive_interval_ms = previous_received_at.try { |previous| (received_at - previous).total_milliseconds.round(1) }
        previous_received_at = received_at
        parse_started_at = Time.instant
    
        begin
          payload = JSON.parse(msg.body_io)
          parsed_at = Time.instant
          payload_timestamp = payload["timestamp"]?.try(&.as_i64)
          now_ms = Time.utc.to_unix_ms
          producer_lag_ms = payload_timestamp.try { |timestamp| now_ms - timestamp if timestamp > now_ms - 86_400_000 && timestamp < now_ms + 60_000 }
    
          callback_started_at = Time.instant
          block.call payload
          callback_duration_ms = (Time.instant - callback_started_at).total_milliseconds.round(1)
          parse_duration_ms = (parsed_at - parse_started_at).total_milliseconds.round(1)
          Log.trace { "[Stream timing] name=#{@name.inspect} frame=#{payload_timestamp || "unknown"} producer_lag_ms=#{producer_lag_ms || "unknown"} receive_interval_ms=#{receive_interval_ms || "first"} parse_ms=#{parse_duration_ms} callback_ms=#{callback_duration_ms}" }
        rescue ex : Exception
          Log.error(exception: ex) { "[Stream] ERROR name=#{@name.inspect}: #{ex.class}: #{ex.message}" }
        ensure
          begin
            @channel.basic_ack(msg.delivery_tag)
          rescue ack_error : Exception
            Log.error(exception: ack_error) { "[Stream] ACK failed: #{ack_error.class}: #{ack_error.message}" }
          end
        end
      end
    
      Log.debug { "[Stream] basic_consume registered name=#{@name.inspect}" }
    end
    
    def stop : Nil
      @stopped = true
      consumer_tag = @consumer_tag
      return unless consumer_tag
    
      @consumer_tag = nil
      @channel.basic_cancel(consumer_tag)
    end
    
    private def consumer_arguments(offset : String?) : ::AMQP::Client::Arguments
      args = {} of String => String
      args["x-stream-offset"] = offset if offset
      ::AMQP::Client::Arguments.new(args)
    end
  end

  module WaitUntil
    def wait_until(
      expected : String,
      timeout : Time::Span? = nil,
      region : ScreenRegion = ScreenRegion.full_screen
    ) : State
      wait_until(expected, timeout, region) {}
    end
    
    def wait_until(
      expected : String,
      timeout : Time::Span? = nil,
      region : ScreenRegion = ScreenRegion.full_screen,
      &trigger
    ) : State
      waiter = Channel(State).new(1)
      replaced_states = 0
      # Never block the AMQP consumer while OCR is processing a frame.
      # Keep only the newest state waiting for the recognizer.
      callback = Proc(State, Nil).new do |state|
        select
        when waiter.send(state)
        else
          select
          when waiter.receive
            replaced_states += 1
          else
            nil
          end
    
          select
          when waiter.send(state)
            nil
          else
            nil
          end
        end
        nil
      end
    
      @mutation_callbacks << callback
      start_mutation_consumers
      Log.debug { "[wait_until] waiting for #{expected.inspect}" }
      yield
    
      recognizer : TextRecognizer? = nil
      started_at = Time.instant
      expected_text = expected.downcase
    
      begin
        loop do
          state = receive_waiting_state(waiter, expected, timeout, started_at)
          received_at = Time.instant
          recognizer = TextRecognizer.new unless recognizer
          text = recognizer.not_nil!.recognize(state, region)
          ocr_duration = Time.instant - received_at
          now_ms = Time.utc.to_unix_ms
          frame_lag_ms = state.timestamp > now_ms - 86_400_000 && state.timestamp < now_ms + 60_000 ? now_ms - state.timestamp : nil
          Log.trace { "[wait_until] frame=#{state.timestamp} OCR_ms=#{ocr_duration.total_milliseconds.round(1)} frame_lag_ms=#{frame_lag_ms || "unknown"} replaced=#{replaced_states} text=#{text.inspect}" }
    
          if text.downcase.includes?(expected_text)
            Log.debug { "[wait_until] matched #{expected.inspect}" }
            return state
          end
        end
      ensure
        recognizer.try(&.close)
      end
    ensure
      @mutation_callbacks.delete(callback) if callback
    end
    
    private def receive_waiting_state(waiter : Channel(State), expected : String, timeout : Time::Span?, started_at : Time::Instant) : State
      return waiter.receive unless timeout
    
      remaining = timeout - (Time.instant - started_at)
      raise "Timed out waiting for #{expected.inspect}" if remaining <= 0.seconds
    
      select
      when state = waiter.receive
        state
      when timeout(remaining)
        raise "Timed out waiting for #{expected.inspect}"
      end
    end
  end

  @display_number : String
  @consumer_prefix : String
  @current_spatial_data = [] of JSON::Any
  @latest_state : State? = nil
  
  def initialize(display_target : String, channel : ::AMQP::Client::Channel)
    @display_number = display_target.delete(':')
    @consumer_prefix = "xephyr-context-#{object_id}"
    @canvas_queue  = Stream.new "xephyr.#{@display_number}.canvas.stream", channel
    @spatial_queue = Queue.new "xephyr.#{@display_number}.telemetry.spatial", channel
  end
  
  def latest_state : State?
    @latest_state
  end
  
  include Private
  include EachMutation
  include WaitUntil
  include Replay

  class Inspector
    getter display : String
    getter context : XephyrContext
    
    def initialize(@display : String, channel : ::AMQP::Client::Channel)
      @context = XephyrContext.new(display, channel)
    end
    
    def watch(ocr : Bool = false, save_dir : String? = nil, count : Int32? = nil) : Nil
      inspect_stream(ocr, save_dir, count) do |block|
        @context.each_mutation(&block)
      end
    end
    
    def replay(offset : String, ocr : Bool = false, save_dir : String? = nil, count : Int32? = nil) : Nil
      inspect_stream(ocr, save_dir, count) do |block|
        @context.replay_mutations(offset, &block)
      end
    end
    
    private def inspect_stream(
      ocr : Bool,
      save_dir : String?,
      count : Int32?,
      &subscribe : Proc(Proc(XephyrContext::State, Nil), Nil)
    ) : Nil
      recognizer = XephyrContext::TextRecognizer.new if ocr
      seen = 0
      done = Channel(Nil).new(1)
    
      begin
        callback = Proc(XephyrContext::State, Nil).new do |state|
          seen += 1
          report(state, recognizer, save_dir)
          done.send(nil) if count && seen >= count
          nil
        end
    
        subscribe.call(callback)
        count ? done.receive : sleep
      ensure
        recognizer.try(&.close)
      end
    end
    
    private def report(
      state : XephyrContext::State,
      recognizer : XephyrContext::TextRecognizer?,
      save_dir : String?
    ) : Nil
      puts "[MUTATION] timestamp=#{state.timestamp} size=#{state.width}x#{state.height} " +
           "pixels=#{state.raw_pixels.size} windows=#{state.windows.size}"
    
      screenshot = Screenshot.new(state, recognizer)
      text = recognizer ? screenshot.recognized_text : nil
      puts "  [OCR] #{text.strip.inspect}" if text
    
      if save_dir
        screenshot.save_to(save_dir, save_image: true, save_text: !text.nil?)
        puts "  [SAVED] #{File.join(save_dir, "frame_#{state.timestamp}.png")}"
        puts "  [SAVED] #{File.join(save_dir, "frame_#{state.timestamp}.txt")}" if text
      end
    end
  end

  class TextRecognition
    class Result
      getter state : State
      getter text : String
      getter region : ScreenRegion
      getter duration : Time::Span
      getter error : String?
      
      def initialize(
        @state : State,
        @text : String,
        @region : ScreenRegion,
        @duration : Time::Span,
        @error : String? = nil
      )
      end
      
      def timestamp : Int64
        @state.timestamp
      end
      
      def success? : Bool
        @error.nil?
      end
    end
  
    struct Task
      getter state : State
      getter region : ScreenRegion
      
      def initialize(@state : State, @region : ScreenRegion)
      end
    end
  
    module Initialize
      def initialize(@context : XephyrContext, language : String = "eng")
        @full_screen = ScreenRegion.full_screen
        @active_region = @full_screen
        @recognizer = TextRecognizer.new(language)
        @pending_states = Channel(Task?).new(1)
        @results = Channel(Result).new(64)
        @worker_done = Channel(Nil).new(1)
        @mutation_callback = Proc(State, Nil).new { |state| enqueue(state) }
      
        spawn { process_pending_states }
      
        begin
          @context.each_mutation(&@mutation_callback)
          if state = @context.latest_state
          enqueue(state)
        end
        rescue ex : Exception
          close
          raise ex
        end
      end
    end
  
    module Private
      private def wait_for_first_result(timeout : Time::Span) : Result
        started_at = Time.instant
      
        loop do
          if result = @latest_result
            return result if same_region?(result.region, @full_screen)
          end
      
          remaining = timeout - (Time.instant - started_at)
          raise "Timed out waiting for the first OCR result" if remaining <= 0.seconds
      
          result = select
          when item = @results.receive
            item
          when timeout(remaining)
            raise "Timed out waiting for the first OCR result"
          end
      
          return result if same_region?(result.region, @full_screen)
        end
      end
      
      private def enqueue(state : State) : Nil
        return if @closed
      
        region = @active_region
        if previous = @last_enqueued_task
          return if state.timestamp < previous.state.timestamp
          return if state.timestamp == previous.state.timestamp && same_region?(region, previous.region)
        end
      
        task = Task.new(state, region)
        @last_enqueued_task = task
        replace_pending(task)
      end
      
      private def replace_pending(task : Task?) : Nil
        select
        when @pending_states.send(task)
          nil
        else
          select
          when @pending_states.receive
            nil
          else
            nil
          end
      
          select
          when @pending_states.send(task)
            nil
          else
            nil
          end
        end
      end
      
      private def process_pending_states : Nil
        begin
          loop do
            task = @pending_states.receive
            break unless task
      
            process(task)
          end
        ensure
          begin
            @recognizer.close
          ensure
            @worker_done.send(nil)
          end
        end
      end
      
      private def process(task : Task) : Nil
        started_at = Time.instant
        result = begin
          text = @recognizer.recognize(task.state, task.region)
          Result.new(task.state, text, task.region, Time.instant - started_at)
        rescue ex : Exception
          Result.new(
            task.state,
            "",
            task.region,
            Time.instant - started_at,
            "#{ex.class}: #{ex.message}"
          )
        end
      
        @latest_result = result
        publish_result(result)
      
        Log.trace do
          "[TextRecognition] processed frame=#{result.timestamp} region=#{result.region.inspect} " +
            "duration_ms=#{result.duration.total_milliseconds.round(1)} success=#{result.success?}"
        end
      end
      
      private def publish_result(result : Result) : Nil
        select
        when @results.send(result)
          nil
        else
          select
          when @results.receive
            nil
          else
            nil
          end
      
          select
          when @results.send(result)
            nil
          else
            nil
          end
        end
      end
      
      private def receive_result(
        expected : String,
        timeout : Time::Span?,
        started_at : Time::Instant
      ) : Result
        return @results.receive unless timeout
      
        remaining = timeout - (Time.instant - started_at)
        raise "Timed out waiting for #{expected.inspect}" if remaining <= 0.seconds
      
        select
        when result = @results.receive
          result
        when timeout(remaining)
          raise "Timed out waiting for #{expected.inspect}"
        end
      end
      
      private def same_region?(first : ScreenRegion, second : ScreenRegion) : Bool
        first.x == second.x &&
          first.y == second.y &&
          first.width == second.width &&
          first.height == second.height
      end
    end
  
    module Public
      # Returns the cached result only when it belongs to the current framebuffer
      # and was recognized using the normal full-screen region.
      def latest_for_current_state : Result?
        return if @closed
      
        state = @context.latest_state || return
        result = @latest_result || return
        return unless result.timestamp == state.timestamp
        return unless same_region?(result.region, @full_screen)
      
        result
      end
      
      # Waits until the current framebuffer (or a newer one) has a full-screen OCR
      # result. Once cached, subsequent calls return that same result immediately.
      def wait_for_current_state(timeout : Time::Span = 10.seconds) : Result
        raise "Text recognition is closed" if @closed
      
        if state = @context.latest_state
          wait_for(state.timestamp, timeout, @full_screen)
        else
          wait_for_first_result(timeout)
        end
      end
      
      def wait_for(
        timestamp : Int64,
        timeout : Time::Span = 10.seconds,
        region : ScreenRegion? = nil
      ) : Result
        raise "Text recognition is closed" if @closed
      
        target_region = region || @full_screen
        if result = @latest_result
          return result if result.timestamp >= timestamp && same_region?(result.region, target_region)
        end
      
        started_at = Time.instant
        loop do
          remaining = timeout - (Time.instant - started_at)
          raise "Timed out waiting for OCR result for frame #{timestamp}" if remaining <= 0.seconds
      
          result = select
          when item = @results.receive
            item
          when timeout(remaining)
            raise "Timed out waiting for OCR result for frame #{timestamp}"
          end
      
          return result if result.timestamp >= timestamp && same_region?(result.region, target_region)
      
          if latest = @latest_result
            return latest if latest.timestamp >= timestamp && same_region?(latest.region, target_region)
          end
        end
      end
      
      # Uses the same background recognizer as wait_for_current_state. A region
      # override is applied to subsequent frames for the duration of this wait.
      # Uses the shared background recognizer and can match either a literal
      # substring or a caller-supplied predicate over recognized text. The optional
      # trigger runs after the initial timestamp is captured, so frames produced
      # while an action is being performed are still eligible for matching.
      def wait_until(
        expected : String,
        timeout : Time::Span? = nil,
        region : ScreenRegion = ScreenRegion.full_screen,
        matcher : Proc(String, Bool)? = nil
      ) : State
        wait_until(expected, timeout, region, matcher) {}
      end
      
      def wait_until(
        expected : String,
        timeout : Time::Span? = nil,
        region : ScreenRegion = ScreenRegion.full_screen,
        matcher : Proc(String, Bool)? = nil,
        &trigger
      ) : State
        raise "Text recognition is closed" if @closed
      
        baseline_timestamp = @context.latest_state.try(&.timestamp) || -1_i64
        @active_region = region
        Log.debug { "[TextRecognition] waiting for #{expected.inspect} in region=#{region.inspect}" }
        started_at = Time.instant
        yield
      
        expected_text = expected.downcase
      
        loop do
          result = receive_result(expected, timeout, started_at)
          next unless result.timestamp > baseline_timestamp
          next unless same_region?(result.region, region)
      
          baseline_timestamp = result.timestamp
          if error = result.error
            raise "OCR failed for frame #{result.timestamp}: #{error}"
          end
      
          Log.trace do
            " [TextRecognition] frame=#{result.timestamp} region=#{region.inspect} " +
              "OCR_ms=#{result.duration.total_milliseconds.round(1)} text=#{result.text.inspect}"
          end
      
          matched = if predicate = matcher
            predicate.call(result.text)
          else
            result.text.downcase.includes?(expected_text)
          end
      
          if matched
            Log.debug { "[TextRecognition] matched #{expected.inspect} at frame=#{result.timestamp}" }
            return result.state
          end
        end
      ensure
        unless @closed
          @active_region = @full_screen
          if state = @context.latest_state
            enqueue(state)
          end
        end
      end
      
      def close : Nil
        return if @closed
      
        @closed = true
        @context.remove_mutation_callback(@mutation_callback)
        replace_pending(nil)
        @worker_done.receive
      end
    end
  
    @recognizer : TextRecognizer
    @pending_states : Channel(Task?)
    @results : Channel(Result)
    @worker_done : Channel(Nil)
    @mutation_callback : Proc(State, Nil)
    @full_screen : ScreenRegion
    @active_region : ScreenRegion
    @last_enqueued_task : Task? = nil
    @latest_result : Result? = nil
    @closed = false
    
    include Initialize
    include Public
    include Private
  end

  class TextRecognizer
    def initialize(@language : String = "eng")
      @closed = false
      @api = LibTesseract.TessBaseAPICreate
      raise "Tesseract failed to create API" if @api.null?
    
      status = LibTesseract.TessBaseAPIInit3(
        @api,
        Pointer(LibC::Char).null,
        @language.to_unsafe.as(LibC::Char*)
      )
    
      if status != 0
        @closed = true
        LibTesseract.TessBaseAPIDelete(@api)
        raise "Tesseract failed to initialize for language #{@language} (exit code #{status})"
      end
    end
    
    def recognize(
      state : XephyrContext::State,
      region : XephyrContext::ScreenRegion = XephyrContext::ScreenRegion.full_screen
    ) : String
      pixels, width, height = grayscale_pixels(state, region)
      recognize(pixels, width, height)
    end
    
    def recognize(pixels : Slice(UInt8), width : Int32, height : Int32) : String
      LibTesseract.TessBaseAPISetImage(
        @api,
        pixels.to_unsafe,
        width,
        height,
        1,
        width
      )
    
      text = LibTesseract.TessBaseAPIGetUTF8Text(@api)
      raise "Tesseract returned no text" if text.null?
    
      begin
        String.new(text.as(UInt8*))
      ensure
        LibTesseract.TessDeleteText(text)
      end
    end
    
    def close
      return if @closed
    
      @closed = true
      LibTesseract.TessBaseAPIEnd(@api)
      LibTesseract.TessBaseAPIDelete(@api)
    end
    
    def finalize
      close
    end
    
    private def grayscale_pixels(
      state : XephyrContext::State,
      region : XephyrContext::ScreenRegion
    ) : Tuple(Slice(UInt8), Int32, Int32)
      x0 = (region.x * state.width).to_i.clamp(0, state.width - 1)
      y0 = (region.y * state.height).to_i.clamp(0, state.height - 1)
      x1 = ((region.x + region.width) * state.width).ceil.to_i.clamp(x0 + 1, state.width)
      y1 = ((region.y + region.height) * state.height).ceil.to_i.clamp(y0 + 1, state.height)
      width = x1 - x0
      height = y1 - y0
      pixels = Slice(UInt8).new(width * height)
      offset = 0
    
      y0.upto(y1 - 1) do |y|
        x0.upto(x1 - 1) do |x|
          pixel = (y * state.width + x) * 4
          b = state.raw_pixels[pixel]
          g = state.raw_pixels[pixel + 1]
          r = state.raw_pixels[pixel + 2]
          pixels[offset] = ((r.to_i * 299 + g.to_i * 587 + b.to_i * 114) // 1000).to_u8
          offset += 1
        end
      end
    
      {pixels, width, height}
    end
  end
end