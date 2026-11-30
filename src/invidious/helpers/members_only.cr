# zeus: members-only videos. YouTube's listings carry a "Members only"
# badge (parsed into `SearchVideo#members_only`), so no extra requests
# are needed. Channel video listings are recorded in
# `members_only_videos`, because Subscriptions and popular are built
# from `channel_videos` rows, which don't keep the badge.
module Invidious::MembersOnly
  extend self

  # Record what a channel videos listing says: badged videos are added,
  # every other listed video is removed (members-first videos that have
  # gone public show again).
  def record(items : Array(SearchItem))
    videos = items.select(SearchVideo)
    return if videos.empty?

    members, others = videos.partition(&.members_only)

    if !members.empty?
      PG_DB.exec(
        "INSERT INTO members_only_videos (id, seen) SELECT unnest($1::text[]), $2 \
         ON CONFLICT (id) DO UPDATE SET seen = EXCLUDED.seen",
        members.map(&.id), Time.utc
      )
    end

    if !others.empty?
      PG_DB.exec("DELETE FROM members_only_videos WHERE id = ANY($1)", others.map(&.id))
    end
  rescue ex
    LOGGER.warn("MembersOnly.record: #{ex.message}")
  end

  # Which of `ids` are known members-only videos.
  def ids(ids : Array(String)) : Array(String)
    return [] of String if ids.empty?

    return PG_DB.query_all("SELECT id FROM members_only_videos WHERE id = ANY($1)", ids.uniq, as: String)
  rescue ex
    LOGGER.warn("MembersOnly.ids: #{ex.message}")
    return [] of String
  end
end
