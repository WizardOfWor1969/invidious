module Invidious::Database::Migrations
  # zeus: videos YouTube lists with a "Members only" badge. Filled from
  # channel video listings (channel refresh, channel pages), read for
  # the MEMBERS ONLY tag on Subscriptions/popular cards and the
  # "Hide members-only videos" Subscriptions preference. A normal
  # (logged) table: a refresh only sees each channel's newest ~30
  # videos, so older entries couldn't be rebuilt if it were lost.
  class CreateMembersOnlyVideos < Migration
    version 15

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.members_only_videos
        (
          id text NOT NULL PRIMARY KEY,
          seen timestamp with time zone NOT NULL
        );
        SQL
    end
  end
end
