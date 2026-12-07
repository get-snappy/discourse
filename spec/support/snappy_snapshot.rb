# frozen_string_literal: true

require "net/http"
require "base64"
require "zlib"
require_relative "theme_screenshot_marker"

# Sends HTML snapshots of system spec pages to a local Snappy client
# (`get-snappy snapshot-run`, https://get-snappy.com) for visual regression
# testing. A no-op unless SNAPPY=1 is set.
#
# Usage:
#   snappy_snapshot(label: "composer-open")
#
# `precision_threshold:` (a percentage, default 99.4 on the server) lowers the
# similarity a snapshot needs to match its baseline. Use it for pages with a
# small element that legitimately settles at different times, such as a
# presence dot or an unread badge fed by background requests:
#
#   screenshot_marker(label: "chat-drawer", precision_threshold: 99)
#
# Every existing `screenshot_marker` call also triggers a snapshot, so the
# theme screenshots matrix runner drives it without changes:
#
#   SNAPPY=1 TAKE_SCREENSHOTS=1 SCREENSHOTS_MODES=light \
#     get-snappy snapshot-run
#   # test_command: bin/rspec --seed 1 spec/system/theme_screenshots_spec.rb
#
# Only the light leg is needed: each capture is sent twice, once rendered
# light and once dark, because the page links both color scheme stylesheets
# behind prefers-color-scheme media queries.
#
# The Snappy client re-renders the HTML in its own browsers, serving every
# other path from `local_dist_dir` (Discourse's public/ directory). It can't
# reach the test server, so the HTML is made self-contained first.
#
# Optional env vars:
#   SNAPPY_ENDPOINT — Snappy client address (default: http://localhost:4050)
#   SNAPPY_MODES    — comma-separated modes to send (default: light,dark)
module SnappySnapshot
  VIEWPORT_HEIGHT = 1200

  def snappy_snapshot(label:, only: nil, wait_for_idle: true, precision_threshold: nil)
    return unless ENV["SNAPPY"] == "1"

    device = ENV["SCREENSHOTS_DEVICE"] || "desktop"
    return if only && only.to_s != device

    theme_name = ENV["SCREENSHOTS_THEME_NAME"] || "default"
    html = nil
    width = nil

    page.driver.with_playwright_page do |pw_page|
      # Capture at the height the snapshot is rendered at: script-computed
      # sizes and lazily rendered lists in the DOM depend on the viewport.
      # Resizing before the idle wait gives resize handlers time to re-lay
      # out the page; capturing straight after the resize keeps the old layout.
      pw_page.set_viewport_size(width: pw_page.viewport_size[:width], height: VIEWPORT_HEIGHT)
      if wait_for_idle
        snappy_wait_for_idle(pw_page)
      else
        snappy_wait_for_frames(pw_page)
      end
      html =
        SnappySnapshot.self_contained_html(
          pw_page.content,
          page.server.base_url,
          blob_data_urls: snappy_blob_data_urls(pw_page),
        )
      width = pw_page.viewport_size[:width]
    end

    snappy_modes.each do |mode|
      SnappySnapshot.post(
        name: "#{device}-#{theme_name}-#{mode}-#{label}",
        html: html,
        options: {
          dimensions: [{ width: width, height: VIEWPORT_HEIGHT }],
          precision_threshold: precision_threshold,
        }.compact,
        playwright_options: {
          full_page: false,
          dark_mode: mode == "dark",
          animations: "disabled",
          caret: "hide",
        },
      )
    end
  end

  def self.self_contained_html(html, server_origin, blob_data_urls: {})
    html = blob_data_urls.reduce(html) { |result, (blob, data)| result.gsub(blob, data) }

    html
      .gsub(%r{<script\b.*?</script>}m, "")
      .gsub(/<link\b[^>]*rel="(?:modulepreload|preload)"[^>]*>/, "")
      .gsub(server_origin, "")
      .gsub(%r{/letter_avatar/([^/"']+)/(\d+)/[^"'\s)]+?\.png}) do
        # Letter avatars are generated per request and keyed by username, so
        # there's no static file the Snappy client could serve for this URL.
        file = LetterAvatar.generate(Regexp.last_match(1), Regexp.last_match(2).to_i)
        "data:image/png;base64,#{Base64.strict_encode64(File.binread(file))}"
      end
  end

  def self.post(payload)
    endpoint = ENV["SNAPPY_ENDPOINT"] || "http://localhost:4050"
    uri = URI("#{endpoint}/snappy-api/snapshot/#{SecureRandom.uuid}")
    response = Net::HTTP.post(uri, payload.to_json, "Content-Type" => "application/json")

    if response.is_a?(Net::HTTPSuccess)
      puts "snappy: #{payload[:name]}"
    else
      raise "Snappy rejected snapshot #{payload[:name]}: #{response.code} #{response.body}"
    end
  rescue Errno::ECONNREFUSED
    raise "No Snappy client at #{endpoint}. Run the specs via `get-snappy snapshot-run`."
  end

  private

  def snappy_modes
    (ENV["SNAPPY_MODES"] || "light,dark").split(",").map(&:strip)
  end

  # Previews of files picked in the browser (e.g. an avatar before upload) use
  # blob: URLs, which only resolve inside the page that created them.
  def snappy_blob_data_urls(pw_page)
    pw_page.evaluate(<<~JS)
      async () => {
        const urls = [...new Set(
          [...document.querySelectorAll("img[src^='blob:']")].map((img) => img.src)
        )];
        const entries = await Promise.all(urls.map(async (url) => {
          try {
            const blob = await (await fetch(url)).blob();
            const data = await new Promise((resolve, reject) => {
              const reader = new FileReader();
              reader.onload = () => resolve(reader.result);
              reader.onerror = () => reject(reader.error);
              reader.readAsDataURL(blob);
            });
            return [url, data];
          } catch {
            // The page has already revoked this URL; it renders blank.
            return null;
          }
        }));
        return Object.fromEntries(entries.filter(Boolean));
      }
    JS
  end

  MESSAGE_BUS_PATH = %r{/message-bus/}

  def snappy_wait_for_idle(pw_page)
    # MessageBus long-polls keep the network busy, so networkidle would
    # otherwise never settle. Unlike screenshot_marker, the block is lifted
    # afterwards so later steps in the spec still receive live updates.
    abort = ->(route, _request) { route.abort }
    pw_page.route(MESSAGE_BUS_PATH, abort)
    begin
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      pw_page.wait_for_load_state(state: "networkidle", timeout: 10_000)
      $stdout.puts "SNAPTIME idle_ok #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}"
    rescue Playwright::TimeoutError
      $stdout.puts "SNAPTIME idle_timeout #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}"
      # page is visually complete; a stray background request is still open
    ensure
      pw_page.unroute(MESSAGE_BUS_PATH, handler: abort)
    end
    snappy_wait_for_frames(pw_page)
  end

  # networkidle can resolve before layout work queued by the resize has run.
  def snappy_wait_for_frames(pw_page)
    pw_page.evaluate(
      "() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)))",
    )
  end
end

module SnappySnapshotMarkerHook
  # Under SNAPPY=1 the marker sends HTML to Snappy in place of Discourse's own
  # PNG capture, which would otherwise wait for the network a second time and
  # take a screenshot nothing uses. It also leaves MessageBus running: the PNG
  # capture blocks /message-bus/ for the rest of the example, which stops
  # specs that assert on live updates after a marker.
  def screenshot_marker(precision_threshold: nil, **marker_options)
    return super(**marker_options) unless ENV["SNAPPY"] == "1"

    snappy_snapshot(
      label: marker_options[:label],
      only: marker_options[:only],
      precision_threshold: precision_threshold,
    )
  end
end

ThemeScreenshotMarker.include(SnappySnapshot)
ThemeScreenshotMarker.prepend(SnappySnapshotMarkerHook)

# Snapshots are compared against a baseline, so the data a spec fabricates
# has to render identically on every run. Run the snapshot job with a fixed
# `--seed` as well, since fabricator sequences (e.g. `bruce#{n}` usernames)
# depend on example order.
#
# The random sources are reseeded both for group setup (`fab!`) and for each
# example. rspec-mocks can't stub outside an example, so SecureRandom is
# stubbed once for the whole run and reads the current generators.
module SnappySeed
  BASE58_CHARS = [*"1".."9", *"A".."H", *"J".."N", *"P".."Z", *"a".."k", *"m".."z"].freeze

  class << self
    attr_reader :color_rng, :base58_rng

    def seed
      (ENV["SNAPPY_SEED"] || 1).to_i
    end

    # Invite keys are shown in invite links. They must also be unique, and
    # records can outlive the scope that created them, so each group and
    # example gets its own base58 sequence, keyed by its description.
    def reset!(key)
      Kernel.srand(seed)
      Faker::Config.random = Random.new(seed)
      @color_rng = Random.new(seed)
      @base58_rng = Random.new(seed ^ Zlib.crc32(key))
    end

    def install!
      reset!("suite")
      hex = SecureRandom.method(:hex)

      # Category colors come from SecureRandom.hex(3), which can't be seeded.
      stubs.stub_object(SecureRandom, :hex) do |length = nil|
        length == 3 ? SnappySeed.color_rng.bytes(3).unpack1("H*") : hex.call(length)
      end

      stubs.stub_object(SecureRandom, :base58) do |length = 16|
        rng = SnappySeed.base58_rng
        Array.new(length) { BASE58_CHARS[rng.rand(BASE58_CHARS.size)] }.join
      end
    end

    private

    def stubs
      @stubs ||= ActiveSupport::Testing::SimpleStubs.new
    end
  end
end

# Runs the server clock from fixed times for snapshot runs, so timestamps on
# fabricated records (e.g. chat message times) render the same on every run.
# The clock keeps ticking rather than standing still, because specs such as
# post_history_spec need successive edits to land at different times.
#
# `fab!` records are created once per group, before any per-example hook, so
# group setup starts at group_time and each example at example_time, an hour
# later. Time must never run backwards past a record's timestamp: Discourse
# would treat an edit as older than the post it changes. Between examples the
# clock returns to between_time, for nested groups' setup.
#
# The times are in the future: auth cookies are issued with an expiry relative
# to the server clock, and the browser checks them against its real clock.
module SnappyClock
  def self.group_time
    @group_time ||= Time.zone.parse(ENV["SNAPPY_TIME"] || "2030-01-15 10:00:00 UTC")
  end

  def self.between_time = group_time + 30.minutes
  def self.example_time = group_time + 1.hour

  def self.run_from(time)
    # A spec that freezes time owns the clock until it unfreezes.
    return if TrackTimeStub.stubbed

    base = time.to_r
    started = monotonic
    now = -> { Time.at(base + monotonic - started) }

    stubs.unstub_all!
    stubs.stub_object(Time, :now) { now.call }
    stubs.stub_object(DateTime, :now) { now.call.to_datetime }
    stubs.stub_object(Date, :today) { now.call.to_date }
  end

  def self.stop!
    stubs.unstub_all!
  end

  def self.monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_second)
  end

  def self.stubs
    @stubs ||= ActiveSupport::Testing::SimpleStubs.new
  end
end

if ENV["SNAPPY"] == "1"
  if defined?(TestProf::BeforeAll)
    group_depth = 0

    TestProf::BeforeAll.configure do |config|
      config.before(:begin) do |scope|
        if group_depth.zero?
          SnappyClock.run_from(SnappyClock.group_time)
          SnappySeed.reset!(scope.metadata[:full_description].to_s)
        end
        group_depth += 1
      end

      config.after(:rollback) do
        group_depth -= 1
        SnappyClock.stop! if group_depth.zero?
      end
    end
  end

  RSpec.configure do |config|
    config.before(:suite) { SnappySeed.install! }

    config.before(:each, type: :system) do |example|
      SnappySeed.reset!(example.full_description)
      SnappyClock.run_from(SnappyClock.example_time)
    end

    config.after(:each, type: :system) do
      # freeze_time stubs Time.now on top of the clock, and rails_helper only
      # removes it after this hook. Restoring the clock underneath it first
      # would leave the frozen time in place for later examples.
      unfreeze_time if TrackTimeStub.stubbed
      SnappyClock.run_from(SnappyClock.between_time)
    end

    # Registered from before(:suite) so it runs at the end of the before(:each)
    # chain, after rails_helper has switched to the Playwright driver. Relative
    # dates ("Today", "2 minutes ago") are computed in the browser.
    config.before(:suite) do
      RSpec.configure do |suite_config|
        suite_config.before(:each, type: :system) do |example|
          BrowserTime.freeze(page, SnappyClock.example_time) unless example.metadata[:time]
        end
      end
    end
  end
end
