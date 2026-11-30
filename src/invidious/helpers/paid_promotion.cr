# zeus: "Includes paid promotion" and "Made with AI" flags for list items
# (search, channel videos, Subscriptions, trending, popular). YouTube's
# listings carry neither flag, so each video is looked up once:
#   - paid: `Videos::Parser.fetch_paid_promotion?` (IOS /player)
#   - AI:   `Videos::Parser.fetch_ai_made?` (WEB /next, field-masked
#           to the title badges, ~500 bytes)
# and both answers are cached in `paid_promotion_cache` (columns
# `flagged` = paid, `ai_made`; NULL = not known yet).
module Invidious::PaidPromotion
  extend self

  # How long a cached answer is trusted.
  CACHE_TTL = 7.days

  # Parallel lookups per page render.
  CONCURRENCY = 12

  # Longest a page render waits for uncached lookups. Lookups still
  # running after this keep going in the background and fill the cache,
  # so the next view of the page has them.
  TIME_BUDGET = 5.seconds

  # After YouTube answers the paid-promotion lookup with a bot check
  # ("Sign in to confirm you're not a bot"), stop sending those lookups
  # for this long: retrying while blocked only prolongs the block.
  BOT_CHECK_BACKOFF = 30.minutes

  @@paid_paused_until : Time = Time::UNIX_EPOCH

  def paid_paused? : Bool
    return Time.utc < @@paid_paused_until
  end

  def report_bot_check(video_id : String, reason : String)
    return if paid_paused?

    @@paid_paused_until = Time.utc + BOT_CHECK_BACKOFF
    LOGGER.warn("fetch_paid_promotion: [#{video_id}] YouTube bot check (#{reason}); \
      pausing paid-promotion lookups for #{BOT_CHECK_BACKOFF.total_minutes.to_i} minutes")
  end

  # {paid, ai}; nil = unknown
  alias Flags = {Bool?, Bool?}

  # Ids of flagged videos in a ChannelVideo list.
  record Flagged, paid : Array(String), ai : Array(String)

  def cached(ids : Array(String)) : Hash(String, Flags)
    result = {} of String => Flags
    return result if ids.empty?

    PG_DB.query_each(
      "SELECT id, flagged, ai_made FROM paid_promotion_cache WHERE id = ANY($1) AND checked > $2",
      ids, Time.utc - CACHE_TTL
    ) do |rs|
      id = rs.read(String)
      paid = rs.read(Bool?)
      ai = rs.read(Bool?)
      result[id] = {paid, ai}
    end

    return result
  rescue ex
    LOGGER.warn("PaidPromotion.cached: #{ex.message}")
    return {} of String => Flags
  end

  # Unknown (nil) values never overwrite a known one.
  def store(id : String, paid : Bool?, ai : Bool?)
    return if paid.nil? && ai.nil?

    PG_DB.exec(
      "INSERT INTO paid_promotion_cache (id, flagged, ai_made, checked) VALUES ($1, $2, $3, $4) \
       ON CONFLICT (id) DO UPDATE SET \
         flagged = COALESCE($2, paid_promotion_cache.flagged), \
         ai_made = COALESCE($3, paid_promotion_cache.ai_made), \
         checked = $4",
      id, paid, ai, Time.utc
    )
  rescue ex
    LOGGER.warn("PaidPromotion.store: [#{id}] #{ex.message}")
  end

  # Returns the known flags for `ids`. Failed or unfinished lookups are
  # nil (read as "not flagged").
  def lookup(ids : Array(String)) : Hash(String, Flags)
    ids = ids.uniq
    result = cached(ids)

    missing = ids.reject do |id|
      flags = result[id]?
      flags && !flags[0].nil? && !flags[1].nil?
    end
    return result if missing.empty?

    queue = ::Channel(String).new(missing.size)
    missing.each { |id| queue.send(id) }
    queue.close

    # Buffered for every answer, so workers never block after we stop
    # waiting.
    done = ::Channel({String, Flags}).new(missing.size)

    known = result.dup
    Math.min(CONCURRENCY, missing.size).times do
      spawn do
        while id = queue.receive?
          old_paid, old_ai = known[id]? || {nil, nil}
          paid = old_paid.nil? ? Invidious::Videos::Parser.fetch_paid_promotion?(id) : old_paid
          ai = old_ai.nil? ? Invidious::Videos::Parser.fetch_ai_made?(id) : old_ai
          store(id, paid, ai)
          done.send({id, {paid, ai}})
        end
      end
    end

    deadline = Time.monotonic + TIME_BUDGET
    missing.size.times do
      remaining = deadline - Time.monotonic
      break if remaining <= Time::Span.zero

      select
      when answer = done.receive
        id, flags = answer
        result[id] = flags
      when timeout(remaining)
        LOGGER.info("PaidPromotion.lookup: time budget hit, rest continues in background")
        break
      end
    end

    return result
  end

  # Returns a copy of `items` with `paid_promotion` / `ai_made` set on
  # flagged SearchVideo items. Never mutates the input (shared arrays).
  def mark(items : Array(T)) : Array(T) forall T
    ids = items.compact_map { |item| item.id if item.is_a?(SearchVideo) }
    return items if ids.empty?

    flags = lookup(ids)
    return items if flags.values.none? { |f| f[0] == true || f[1] == true }

    return items.map do |item|
      if item.is_a?(SearchVideo) && (f = flags[item.id]?)
        video = item
        video.paid_promotion = (f[0] == true)
        video.ai_made = (f[1] == true)
        video.as(T)
      else
        item
      end
    end
  end

  # ChannelVideo (Subscriptions, popular) can't carry flags: its
  # `to_tuple` feeds the positional channel_videos INSERT, so a new
  # instance var would break it. Instead, routes put the flagged ids in
  # `env` (for the cards, see `set_env`) and use `prefix_titles` for
  # API output.
  def flagged(items : Array(ChannelVideo)) : Flagged
    return Flagged.new([] of String, [] of String) if items.empty?

    flags = lookup(items.map(&.id))
    return Flagged.new(
      flags.select { |_, f| f[0] == true }.keys,
      flags.select { |_, f| f[1] == true }.keys
    )
  end

  def set_env(env, flagged : Flagged)
    env.set "paid_promotion_ids", flagged.paid
    env.set "ai_made_ids", flagged.ai
  end

  def title_prefix(paid : Bool, ai : Bool) : String
    prefix = ""
    prefix += "[PAID PROMOTION] " if paid
    prefix += "[AI] " if ai
    return prefix
  end

  # Copies (never mutates the input; the popular array is shared).
  def prefix_titles(items : Array(ChannelVideo), flagged : Flagged) : Array(ChannelVideo)
    return items if flagged.paid.empty? && flagged.ai.empty?

    return items.map do |item|
      prefix = title_prefix(flagged.paid.includes?(item.id), flagged.ai.includes?(item.id))
      if prefix.empty?
        item
      else
        copy = item
        copy.title = prefix + copy.title
        copy
      end
    end
  end
end
