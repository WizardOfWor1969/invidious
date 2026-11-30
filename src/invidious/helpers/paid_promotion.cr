# zeus: "Includes paid promotion" and "Made with AI" flags for list items
# (search, channel videos, Subscriptions, trending, popular). YouTube's
# listings carry neither flag, so each video is looked up once:
#   - paid: `Videos::Parser.fetch_paid_promotion?` (IOS /player)
#   - AI:   `Videos::Parser.fetch_ai_made?` (WEB /next, field-masked
#           to the title badges, ~500 bytes)
#   - SponsorBlock ad reports: `Invidious::SponsorBlock.ads?` (shown
#           as PAID PROMOTION too)
# and the answers are cached in `paid_promotion_cache` (columns
# `flagged` = paid, `ai_made`, `sponsorblock`; NULL = not known yet).
module Invidious::PaidPromotion
  extend self

  # How long a cached answer is trusted.
  CACHE_TTL = 7.days

  # "No ads reported" by SponsorBlock goes stale quickly: segments are
  # often submitted in the days after upload. Positive answers use
  # CACHE_TTL.
  SPONSORBLOCK_NEGATIVE_TTL = 1.day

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

  # {paid (YouTube), ai, sponsorblock}; nil = unknown
  alias Flags = {Bool?, Bool?, Bool?}

  # Ids of flagged videos in a ChannelVideo list. `paid` = YouTube's
  # flag, `sponsorblock` = ads reported on SponsorBlock; either one
  # shows as PAID PROMOTION. `members_only` = YouTube's "Members only"
  # badge (see Invidious::MembersOnly).
  record Flagged, paid : Array(String), ai : Array(String), sponsorblock : Array(String),
    members_only : Array(String) = [] of String do
    def paid_promotion?(id : String) : Bool
      paid.includes?(id) || sponsorblock.includes?(id)
    end
  end

  # Shown under the banner / in tooltips.
  def source_text(youtube : Bool, sponsorblock : Bool) : String
    if youtube && sponsorblock
      "Flagged by YouTube and reported on SponsorBlock"
    elsif sponsorblock
      "Ads reported on SponsorBlock"
    else
      "The creator declared that this video includes paid promotion"
    end
  end

  # For the API: which sources flagged the video.
  def sources(youtube : Bool, sponsorblock : Bool) : Array(String)
    result = [] of String
    result << "youtube" if youtube
    result << "sponsorblock" if sponsorblock
    return result
  end

  def cached(ids : Array(String)) : Hash(String, Flags)
    result = {} of String => Flags
    return result if ids.empty?

    # Stale columns read as NULL, so only they get looked up again.
    PG_DB.query_each(
      "SELECT id, \
         CASE WHEN checked > $2 THEN flagged END, \
         CASE WHEN checked > $2 THEN ai_made END, \
         CASE WHEN sponsorblock_checked > (CASE WHEN sponsorblock THEN $2 ELSE $3 END) THEN sponsorblock END \
       FROM paid_promotion_cache WHERE id = ANY($1)",
      ids, Time.utc - CACHE_TTL, Time.utc - SPONSORBLOCK_NEGATIVE_TTL
    ) do |rs|
      id = rs.read(String)
      paid = rs.read(Bool?)
      ai = rs.read(Bool?)
      sb = rs.read(Bool?)
      result[id] = {paid, ai, sb}
    end

    return result
  rescue ex
    LOGGER.warn("PaidPromotion.cached: #{ex.message}")
    return {} of String => Flags
  end

  # Unknown (nil) values never overwrite a known one. `checked` dates
  # the YouTube flags, `sponsorblock_checked` the SponsorBlock answer;
  # each is only bumped when its value(s) were looked up.
  def store(id : String, paid : Bool?, ai : Bool?, sponsorblock : Bool? = nil)
    return if paid.nil? && ai.nil? && sponsorblock.nil?

    now = Time.utc
    youtube_checked = (paid.nil? && ai.nil?) ? Time::UNIX_EPOCH : now
    sb_checked = sponsorblock.nil? ? nil : now

    PG_DB.exec(
      "INSERT INTO paid_promotion_cache (id, flagged, ai_made, checked, sponsorblock, sponsorblock_checked) \
       VALUES ($1, $2, $3, $4, $5, $6) \
       ON CONFLICT (id) DO UPDATE SET \
         flagged = COALESCE(EXCLUDED.flagged, paid_promotion_cache.flagged), \
         ai_made = COALESCE(EXCLUDED.ai_made, paid_promotion_cache.ai_made), \
         checked = CASE WHEN EXCLUDED.flagged IS NULL AND EXCLUDED.ai_made IS NULL \
                   THEN paid_promotion_cache.checked ELSE EXCLUDED.checked END, \
         sponsorblock = COALESCE(EXCLUDED.sponsorblock, paid_promotion_cache.sponsorblock), \
         sponsorblock_checked = COALESCE(EXCLUDED.sponsorblock_checked, paid_promotion_cache.sponsorblock_checked)",
      id, paid, ai, youtube_checked, sponsorblock, sb_checked
    )
  rescue ex
    LOGGER.warn("PaidPromotion.store: [#{id}] #{ex.message}")
  end

  # Watch page: the SponsorBlock answer from the cache, else a fresh
  # lookup (stored). nil = unknown.
  def sponsorblock_ads?(id : String) : Bool?
    cached_sb = cached([id])[id]?.try &.[2]
    return cached_sb unless cached_sb.nil?

    sb = Invidious::SponsorBlock.ads?(id)
    store(id, nil, nil, sb)
    return sb
  end

  # Returns the known flags for `ids`. Failed or unfinished lookups are
  # nil (read as "not flagged").
  def lookup(ids : Array(String)) : Hash(String, Flags)
    ids = ids.uniq
    result = cached(ids)

    missing = ids.reject do |id|
      flags = result[id]?
      flags && !flags[0].nil? && !flags[1].nil? && !flags[2].nil?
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
          old_paid, old_ai, old_sb = known[id]? || {nil, nil, nil}
          paid = old_paid.nil? ? Invidious::Videos::Parser.fetch_paid_promotion?(id) : nil
          ai = old_ai.nil? ? Invidious::Videos::Parser.fetch_ai_made?(id) : nil
          sb = old_sb.nil? ? Invidious::SponsorBlock.ads?(id) : nil
          # Only freshly looked-up values are stored (keeps each
          # column's timestamp honest).
          store(id, paid, ai, sb)
          done.send({id, {paid.nil? ? old_paid : paid, ai.nil? ? old_ai : ai, sb.nil? ? old_sb : sb}})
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
    return items if flags.values.none? { |f| f[0] == true || f[1] == true || f[2] == true }

    return items.map do |item|
      if item.is_a?(SearchVideo) && (f = flags[item.id]?)
        video = item
        video.paid_promotion = (f[0] == true)
        video.ai_made = (f[1] == true)
        video.sponsorblock_ads = (f[2] == true)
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
    return Flagged.new([] of String, [] of String, [] of String) if items.empty?

    ids = items.map(&.id)
    flags = lookup(ids)
    return Flagged.new(
      flags.select { |_, f| f[0] == true }.keys,
      flags.select { |_, f| f[1] == true }.keys,
      flags.select { |_, f| f[2] == true }.keys,
      Invidious::MembersOnly.ids(ids)
    )
  end

  def set_env(env, flagged : Flagged)
    env.set "paid_promotion_ids", flagged.paid
    env.set "ai_made_ids", flagged.ai
    env.set "sponsorblock_ids", flagged.sponsorblock
    env.set "members_only_ids", flagged.members_only
  end

  # Subscriptions with hide_paid_promotion: drop flagged videos (the SQL
  # in get_subscription_feed already skipped the ones cached before).
  def reject_paid(items : Array(ChannelVideo), flagged : Flagged) : Array(ChannelVideo)
    return items.reject { |item| flagged.paid_promotion?(item.id) }
  end

  # Subscriptions with hide_members_only (same two stages as above).
  def reject_members_only(items : Array(ChannelVideo), flagged : Flagged) : Array(ChannelVideo)
    return items.reject { |item| flagged.members_only.includes?(item.id) }
  end

  def title_prefix(paid : Bool, ai : Bool, members_only : Bool = false) : String
    prefix = ""
    prefix += "[MEMBERS ONLY] " if members_only
    prefix += "[PAID PROMOTION] " if paid
    prefix += "[AI] " if ai
    return prefix
  end

  # Copies (never mutates the input; the popular array is shared).
  def prefix_titles(items : Array(ChannelVideo), flagged : Flagged) : Array(ChannelVideo)
    return items if flagged.paid.empty? && flagged.ai.empty? && flagged.sponsorblock.empty? && flagged.members_only.empty?

    return items.map do |item|
      prefix = title_prefix(flagged.paid_promotion?(item.id), flagged.ai.includes?(item.id), flagged.members_only.includes?(item.id))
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
