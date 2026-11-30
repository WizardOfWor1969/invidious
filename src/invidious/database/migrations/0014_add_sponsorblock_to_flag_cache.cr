module Invidious::Database::Migrations
  # zeus: the paid_promotion_cache also caches whether SponsorBlock users
  # reported ads in the video. Own timestamp, because "none reported"
  # goes stale faster (segments get submitted after upload) than
  # YouTube's flags.
  class AddSponsorblockToFlagCache < Migration
    version 14

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        ALTER TABLE public.paid_promotion_cache
        ADD COLUMN IF NOT EXISTS sponsorblock boolean;
        SQL

      conn.exec <<-SQL
        ALTER TABLE public.paid_promotion_cache
        ADD COLUMN IF NOT EXISTS sponsorblock_checked timestamp with time zone;
        SQL
    end
  end
end
