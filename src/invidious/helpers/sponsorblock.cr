require "digest/sha256"

# zeus: second source for the PAID PROMOTION label. Many sponsored videos
# never tick YouTube's "Includes paid promotion" box, but SponsorBlock
# users mark the ad reads. A video counts as an ad video when it has a
# `sponsor` segment (skip or mute) or whole-video label, or an
# `exclusive_access` label (features a product the creator was given).
#
# Deliberately NOT counted: `selfpromo` (merch, Patreon, collaborator
# shout-outs; also where subscribe asks get mis-filed) and `interaction`
# (like/subscribe reminders).
#
# Queried privately via the hash-prefix endpoint: only the first 4 hex
# chars of sha256(video id) leave zeus, and the reply covers ~65 videos.
module Invidious::SponsorBlock
  extend self

  API_HOST     = URI.parse("https://sponsor.ajay.app")
  CATEGORIES   = %w[sponsor exclusive_access]
  ACTION_TYPES = %w[skip mute full]
  PREFIX_CHARS = 4
  TIMEOUT      = 5.seconds

  # After a 429 (rate limited), stop querying for this long.
  RATE_LIMIT_BACKOFF = 10.minutes

  @@paused_until : Time = Time::UNIX_EPOCH

  def paused? : Bool
    return Time.utc < @@paused_until
  end

  # true = has ad segments/labels, false = none reported, nil = lookup
  # failed (don't cache).
  def ads?(video_id : String) : Bool?
    return nil if paused?

    prefix = Digest::SHA256.hexdigest(video_id)[0, PREFIX_CHARS]
    params = URI::Params.encode({
      "categories"  => CATEGORIES.to_json,
      "actionTypes" => ACTION_TYPES.to_json,
      "service"     => "YouTube",
    })

    client = HTTP::Client.new(API_HOST)
    client.connect_timeout = TIMEOUT
    client.read_timeout = TIMEOUT
    response = client.get("/api/skipSegments/#{prefix}?#{params}", headers: HTTP::Headers{"User-Agent" => "Invidious"})
    client.close

    case response.status_code
    when 200
      entries = JSON.parse(response.body).as_a
      entry = entries.find { |e| e["videoID"]?.try(&.as_s) == video_id }
      return false if entry.nil?
      return entry["segments"].as_a.any? do |segment|
        CATEGORIES.includes?(segment["category"]?.try(&.as_s)) &&
          ACTION_TYPES.includes?(segment["actionType"]?.try(&.as_s))
      end
    when 404
      # No video with this prefix has matching segments.
      return false
    when 429
      @@paused_until = Time.utc + RATE_LIMIT_BACKOFF
      LOGGER.warn("SponsorBlock: rate limited; pausing lookups for #{RATE_LIMIT_BACKOFF.total_minutes.to_i} minutes")
      return nil
    else
      LOGGER.warn("SponsorBlock: [#{video_id}] HTTP #{response.status_code}")
      return nil
    end
  rescue ex
    LOGGER.warn("SponsorBlock: [#{video_id}] #{ex.message}")
    return nil
  end
end
