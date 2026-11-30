# zeus: "Includes paid promotion" flag for list items (search results,
# channel video listings). YouTube's listings don't carry the flag, so
# each video is looked up with `Videos::Parser.fetch_paid_promotion?`
# (one IOS /player request) and cached in `paid_promotion_cache`.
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

  def cached(ids : Array(String)) : Hash(String, Bool)
    result = {} of String => Bool
    return result if ids.empty?

    PG_DB.query_each(
      "SELECT id, flagged FROM paid_promotion_cache WHERE id = ANY($1) AND checked > $2",
      ids, Time.utc - CACHE_TTL
    ) do |rs|
      id = rs.read(String)
      result[id] = rs.read(Bool)
    end

    return result
  rescue ex
    LOGGER.warn("PaidPromotion.cached: #{ex.message}")
    return {} of String => Bool
  end

  def store(id : String, flagged : Bool)
    PG_DB.exec(
      "INSERT INTO paid_promotion_cache (id, flagged, checked) VALUES ($1, $2, $3) \
       ON CONFLICT (id) DO UPDATE SET flagged = $2, checked = $3",
      id, flagged, Time.utc
    )
  rescue ex
    LOGGER.warn("PaidPromotion.store: [#{id}] #{ex.message}")
  end

  # Returns the known flags for `ids`. Failed or unfinished lookups are
  # simply missing from the result (read as "not flagged").
  def lookup(ids : Array(String)) : Hash(String, Bool)
    ids = ids.uniq
    result = cached(ids)

    missing = ids.reject { |id| result.has_key?(id) }
    return result if missing.empty?

    queue = ::Channel(String).new(missing.size)
    missing.each { |id| queue.send(id) }
    queue.close

    # Buffered for every answer, so workers never block after we stop
    # waiting.
    done = ::Channel({String, Bool?}).new(missing.size)

    Math.min(CONCURRENCY, missing.size).times do
      spawn do
        while id = queue.receive?
          flagged = Invidious::Videos::Parser.fetch_paid_promotion?(id)
          store(id, flagged) unless flagged.nil?
          done.send({id, flagged})
        end
      end
    end

    deadline = Time.monotonic + TIME_BUDGET
    missing.size.times do
      remaining = deadline - Time.monotonic
      break if remaining <= Time::Span.zero

      select
      when answer = done.receive
        id, flagged = answer
        result[id] = flagged unless flagged.nil?
      when timeout(remaining)
        LOGGER.info("PaidPromotion.lookup: time budget hit, rest continues in background")
        break
      end
    end

    return result
  end

  # Returns a copy of `items` with `paid_promotion` set on flagged
  # SearchVideo items. Never mutates the input (shared arrays exist).
  def mark(items : Array(T)) : Array(T) forall T
    ids = items.compact_map { |item| item.id if item.is_a?(SearchVideo) }
    return items if ids.empty?

    flags = lookup(ids)
    return items if !flags.values.any?

    return items.map do |item|
      if item.is_a?(SearchVideo) && flags[item.id]?
        video = item
        video.paid_promotion = true
        video.as(T)
      else
        item
      end
    end
  end

  # ChannelVideo (Subscriptions, popular) can't carry a flag: its
  # `to_tuple` feeds the positional channel_videos INSERT, so a new
  # instance var would break it. Instead, routes put the flagged ids in
  # `env` (for the cards) and use `prefix_titles` for API output.
  def flagged_ids(items : Array(ChannelVideo)) : Array(String)
    return [] of String if items.empty?

    flags = lookup(items.map(&.id))
    return flags.select { |_, flagged| flagged }.keys
  end

  # Copies (never mutates the input; the popular array is shared).
  def prefix_titles(items : Array(ChannelVideo), flagged : Array(String)) : Array(ChannelVideo)
    return items if flagged.empty?

    return items.map do |item|
      if flagged.includes?(item.id)
        copy = item
        copy.title = "[PAID PROMOTION] #{copy.title}"
        copy
      else
        item
      end
    end
  end
end
