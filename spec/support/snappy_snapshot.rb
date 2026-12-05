# frozen_string_literal: true

require "net/http"
require "base64"
require_relative "theme_screenshot_marker"

# Sends HTML snapshots of system spec pages to a local Snappy client
# (`get-snappy snapshot-run`, https://get-snappy.com) for visual regression
# testing. A no-op unless SNAPPY=1 is set.
#
# Usage:
#   snappy_snapshot(label: "composer-open")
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

  # Chat message times come from the server clock when the spec creates the
  # message, so they change on every run.
  MASK_SELECTORS = %w[.chat-message-info__date .chat-message-left-gutter__date].freeze

  # Replaces Math.random with a seeded generator (mulberry32), so client-side
  # random choices such as the theme card placeholder art repeat between runs.
  SEEDED_MATH_RANDOM = <<~JS
    (() => {
      let state = %<seed>d >>> 0;
      Math.random = () => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = state;
        t = Math.imul(t ^ (t >>> 15), t | 1);
        t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
    })();
  JS

  def snappy_snapshot(label:, only: nil)
    return unless ENV["SNAPPY"] == "1"

    device = ENV["SCREENSHOTS_DEVICE"] || "desktop"
    return if only && only.to_s != device

    theme_name = ENV["SCREENSHOTS_THEME_NAME"] || "default"
    html = nil
    width = nil

    page.driver.with_playwright_page do |pw_page|
      snappy_wait_for_idle(pw_page)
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
        },
        playwright_options: {
          full_page: false,
          dark_mode: mode == "dark",
          animations: "disabled",
          caret: "hide",
          mask: MASK_SELECTORS,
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
          const blob = await (await fetch(url)).blob();
          const data = await new Promise((resolve) => {
            const reader = new FileReader();
            reader.onload = () => resolve(reader.result);
            reader.readAsDataURL(blob);
          });
          return [url, data];
        }));
        return Object.fromEntries(entries);
      }
    JS
  end

  def snappy_wait_for_idle(pw_page)
    # MessageBus long-polls keep the network busy, so networkidle would
    # otherwise never settle. screenshot_marker does the same.
    unless @message_bus_blocked
      pw_page.route(%r{/message-bus/}, ->(route, _request) { route.abort })
      @message_bus_blocked = true
    end
    pw_page.wait_for_load_state(state: "networkidle", timeout: 10_000)
  rescue Playwright::TimeoutError
    # page is visually complete; a stray background request is still open
  end
end

module SnappySnapshotMarkerHook
  def screenshot_marker(label:, only: nil)
    super
    snappy_snapshot(label: label, only: only)
  end
end

ThemeScreenshotMarker.include(SnappySnapshot)
ThemeScreenshotMarker.prepend(SnappySnapshotMarkerHook)

# Installed on first navigation rather than in a before hook: support files
# load before rails_helper registers the hook that switches to the Playwright
# driver, so an earlier before hook would reach the wrong driver.
module SnappySeededBrowserRandom
  def visit(...)
    if ENV["SNAPPY"] == "1" && driver.respond_to?(:with_playwright_page)
      driver.with_playwright_page do |pw_page|
        unless pw_page.instance_variable_get(:@snappy_seeded_random)
          seed = (ENV["SNAPPY_SEED"] || 1).to_i
          pw_page.add_init_script(script: format(SnappySnapshot::SEEDED_MATH_RANDOM, seed: seed))
          pw_page.instance_variable_set(:@snappy_seeded_random, true)
        end
      end
    end

    super
  end
end

Capybara::Session.prepend(SnappySeededBrowserRandom)

# Snapshots are compared against a baseline, so the data a spec fabricates
# has to render identically on every run. Run the snapshot job with a fixed
# `--seed` as well, since fabricator sequences (e.g. `bruce#{n}` usernames)
# depend on example order.
RSpec.configure do |config|
  config.before(:each, type: :system) do
    next unless ENV["SNAPPY"] == "1"

    seed = (ENV["SNAPPY_SEED"] || 1).to_i
    Kernel.srand(seed)
    Faker::Config.random = Random.new(seed)

    # Category colors come from SecureRandom.hex(3), which can't be seeded.
    color_rng = Random.new(seed)
    allow(SecureRandom).to receive(:hex).and_call_original
    allow(SecureRandom).to receive(:hex).with(3) { color_rng.bytes(3).unpack1("H*") }
  end
end
